package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/curve25519"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

// redirectDialer stands in for netstack: every target goes to one loopback address.
type redirectDialer struct {
	to    string
	dials atomic.Int32
	seen  chan string
}

func (d *redirectDialer) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	d.dials.Add(1)
	select {
	case d.seen <- address:
	default:
	}
	var nd net.Dialer
	return nd.DialContext(ctx, network, d.to)
}

func newRedirectTunnel(to *net.UDPAddr) (*tunnel, *redirectDialer) {
	d := &redirectDialer{to: to.String(), seen: make(chan string, 16)}
	return &tunnel{endpoint: "fake:1", tnet: d}, d
}

// udpEcho answers every datagram with "<name>:<payload>" and reports the payloads it got.
func udpEcho(t *testing.T, name string) (*net.UDPAddr, <-chan string) {
	t.Helper()
	pc, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = pc.Close() })
	got := make(chan string, 1024)
	go func() {
		buf := make([]byte, 65535)
		for {
			n, from, err := pc.ReadFromUDP(buf)
			if err != nil {
				return
			}
			select {
			case got <- string(buf[:n]):
			default:
			}
			_, _ = pc.WriteToUDP(append([]byte(name+":"), buf[:n]...), from)
		}
	}()
	return pc.LocalAddr().(*net.UDPAddr), got
}

func socksServer(t *testing.T, active *atomic.Pointer[tunnel]) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			wg.Add(1)
			go func() {
				defer wg.Done()
				handleSOCKS5Conn(c, active)
			}()
		}
	}()
	t.Cleanup(func() {
		_ = ln.Close()
		wg.Wait()
	})
	return ln.Addr().String()
}

// socksRequest negotiates no-auth, sends one request and returns the control connection and reply.
func socksRequest(t *testing.T, server string, request []byte) (net.Conn, []byte) {
	t.Helper()
	c, err := net.Dial("tcp", server)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = c.Close() })
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err := c.Write([]byte{0x05, 0x01, 0x00}); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(c, make([]byte, 2)); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Write(request); err != nil {
		t.Fatal(err)
	}
	reply := make([]byte, 10)
	if _, err := io.ReadFull(c, reply); err != nil {
		t.Fatal(err)
	}
	return c, reply
}

func associate(t *testing.T, server string) (net.Conn, *net.UDPAddr) {
	t.Helper()
	c, reply := socksRequest(t, server, []byte{0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
	if reply[1] != 0x00 || reply[3] != 0x01 {
		t.Fatalf("UDP ASSOCIATE reply: % x", reply)
	}
	relay := &net.UDPAddr{IP: net.IP(reply[4:8]), Port: int(binary.BigEndian.Uint16(reply[8:10]))}
	if !relay.IP.Equal(net.IPv4(127, 0, 0, 1)) || relay.Port == 0 {
		t.Fatalf("relay address = %v, want a port on the address the client reached", relay)
	}
	return c, relay
}

func udpClient(t *testing.T) *net.UDPConn {
	t.Helper()
	pc, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = pc.Close() })
	return pc
}

func datagram(target netip.AddrPort, payload string) []byte {
	b := append([]byte{0, 0, 0, 0x01}, target.Addr().AsSlice()...)
	b = binary.BigEndian.AppendUint16(b, target.Port())
	return append(b, payload...)
}

func domainDatagram(host string, port uint16, payload string) []byte {
	b := append([]byte{0, 0, 0, 0x03, byte(len(host))}, host...)
	b = binary.BigEndian.AppendUint16(b, port)
	return append(b, payload...)
}

func send(t *testing.T, from *net.UDPConn, to *net.UDPAddr, b []byte) {
	t.Helper()
	if _, err := from.WriteToUDP(b, to); err != nil {
		t.Fatal(err)
	}
}

func receive(t *testing.T, on *net.UDPConn) []byte {
	t.Helper()
	_ = on.SetReadDeadline(time.Now().Add(10 * time.Second))
	buf := make([]byte, 65535)
	n, _, err := on.ReadFromUDP(buf)
	if err != nil {
		t.Fatalf("no reply through the relay: %v", err)
	}
	return buf[:n]
}

func borrowers(tun *tunnel) int {
	tun.mu.Lock()
	defer tun.mu.Unlock()
	return tun.clients
}

func waitFor(t *testing.T, what string, done func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !done() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestSOCKS5UDPRelaysBothWays(t *testing.T) {
	echo, _ := udpEcho(t, "echo")
	tun, dialer := newRedirectTunnel(echo)
	var active atomic.Pointer[tunnel]
	active.Store(tun)
	_, relay := associate(t, socksServer(t, &active))
	client := udpClient(t)

	for _, request := range [][]byte{
		datagram(netip.MustParseAddrPort("192.0.2.1:53"), "ping"),
		domainDatagram("example.test", 443, "ping"),
	} {
		send(t, client, relay, request)
		reply := receive(t, client)
		header := request[:len(request)-len("ping")]
		if want := append(append([]byte(nil), header...), "echo:ping"...); !bytes.Equal(reply, want) {
			t.Fatalf("reply = % x, want % x", reply, want)
		}
	}
	targets := []string{<-dialer.seen, <-dialer.seen}
	if got := strings.Join(targets, " "); got != "192.0.2.1:53 example.test:443" {
		t.Fatalf("dialed targets = %q", got)
	}
}

func TestSOCKS5UDPDropsFragmentsAndOtherSources(t *testing.T) {
	echo, got := udpEcho(t, "echo")
	tun, _ := newRedirectTunnel(echo)
	var active atomic.Pointer[tunnel]
	active.Store(tun)
	_, relay := associate(t, socksServer(t, &active))
	client, stranger := udpClient(t), udpClient(t)
	target := netip.MustParseAddrPort("192.0.2.1:53")

	fragment := datagram(target, "fragment")
	fragment[2] = 1
	send(t, client, relay, fragment)
	send(t, client, relay, datagram(target, "first"))
	receive(t, client)
	send(t, stranger, relay, datagram(target, "stranger"))
	send(t, client, relay, datagram(target, "second"))
	receive(t, client)

	if first, second := <-got, <-got; first != "first" || second != "second" {
		t.Fatalf("target received %q then %q, want only the client's whole datagrams", first, second)
	}
}

func TestSOCKS5UDPEndsWithControlConnection(t *testing.T) {
	echo, _ := udpEcho(t, "echo")
	tun, _ := newRedirectTunnel(echo)
	var active atomic.Pointer[tunnel]
	active.Store(tun)
	control, relay := associate(t, socksServer(t, &active))
	client := udpClient(t)
	send(t, client, relay, datagram(netip.MustParseAddrPort("192.0.2.1:53"), "ping"))
	receive(t, client)
	if borrowers(tun) != 1 {
		t.Fatalf("an open flow must hold the tunnel, borrowers = %d", borrowers(tun))
	}

	_ = control.Close()
	waitFor(t, "the tunnel to be released", func() bool { return borrowers(tun) == 0 })
	waitFor(t, "the relay port to close", func() bool {
		pc, err := net.ListenUDP("udp", relay)
		if err != nil {
			return false
		}
		_ = pc.Close()
		return true
	})
}

func TestSOCKS5UDPMovesToNewTunnel(t *testing.T) {
	echoOld, _ := udpEcho(t, "old")
	echoNew, _ := udpEcho(t, "new")
	old, _ := newRedirectTunnel(echoOld)
	fresh, _ := newRedirectTunnel(echoNew)
	var active atomic.Pointer[tunnel]
	active.Store(old)
	_, relay := associate(t, socksServer(t, &active))
	client := udpClient(t)
	request := datagram(netip.MustParseAddrPort("192.0.2.1:53"), "ping")

	send(t, client, relay, request)
	if reply := receive(t, client); !bytes.HasSuffix(reply, []byte("old:ping")) {
		t.Fatalf("reply = %q", reply)
	}
	active.Store(fresh)
	old.Retire()
	send(t, client, relay, request)
	if reply := receive(t, client); !bytes.HasSuffix(reply, []byte("new:ping")) {
		t.Fatalf("after the switch reply = %q", reply)
	}
	waitFor(t, "the retired tunnel to close", func() bool {
		old.mu.Lock()
		defer old.mu.Unlock()
		return old.closed
	})
}

func TestSOCKS5UDPClosesIdleFlow(t *testing.T) {
	previous := socksUDPIdleTimeout
	socksUDPIdleTimeout = 100 * time.Millisecond
	t.Cleanup(func() { socksUDPIdleTimeout = previous })

	echo, _ := udpEcho(t, "echo")
	tun, dialer := newRedirectTunnel(echo)
	var active atomic.Pointer[tunnel]
	active.Store(tun)
	_, relay := associate(t, socksServer(t, &active))
	client := udpClient(t)
	request := datagram(netip.MustParseAddrPort("192.0.2.1:53"), "ping")

	send(t, client, relay, request)
	receive(t, client)
	waitFor(t, "the idle flow to close", func() bool { return borrowers(tun) == 0 })
	send(t, client, relay, request) // the association itself is still open
	receive(t, client)
	if got := dialer.dials.Load(); got != 2 {
		t.Fatalf("dials = %d, want a new flow after the idle one closed", got)
	}
}

func TestSOCKS5UDPLimitsFlows(t *testing.T) {
	echo, _ := udpEcho(t, "echo")
	tun, dialer := newRedirectTunnel(echo)
	var active atomic.Pointer[tunnel]
	active.Store(tun)
	_, relay := associate(t, socksServer(t, &active))
	client := udpClient(t)

	for port := 1; port <= socksUDPMaxFlows+20; port++ {
		send(t, client, relay, datagram(netip.AddrPortFrom(netip.MustParseAddr("192.0.2.1"), uint16(port)), "x"))
		time.Sleep(time.Millisecond)
	}
	waitFor(t, "the flows to be dialed", func() bool { return dialer.dials.Load() >= socksUDPMaxFlows })
	time.Sleep(100 * time.Millisecond)
	if got := dialer.dials.Load(); got != socksUDPMaxFlows {
		t.Fatalf("dials = %d, want the cap of %d", got, socksUDPMaxFlows)
	}
}

func TestSOCKS5UDPWithoutTunnel(t *testing.T) {
	var active atomic.Pointer[tunnel]
	_, reply := socksRequest(t, socksServer(t, &active), []byte{0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
	if reply[1] != 0x01 {
		t.Fatalf("REP = 0x%02x, want 0x01", reply[1])
	}
}

func TestParseSOCKS5Datagram(t *testing.T) {
	v6 := append([]byte{0, 0, 0, 0x04}, netip.MustParseAddr("2606:4700::1111").AsSlice()...)
	mapped := append([]byte{0, 0, 0, 0x04}, netip.MustParseAddr("::ffff:192.0.2.7").AsSlice()...)
	for _, tc := range []struct {
		name   string
		packet []byte
		target string
		header int
	}{
		{"ipv4", datagram(netip.MustParseAddrPort("192.0.2.1:53"), "data"), "192.0.2.1:53", 10},
		{"ipv6", append(v6, 0, 53), "[2606:4700::1111]:53", 22},
		{"ipv4-mapped", append(mapped, 0, 53), "192.0.2.7:53", 22},
		{"domain", domainDatagram("example.test", 443, "data"), "example.test:443", 19},
		{"fragment", []byte{0, 0, 1, 0x01, 192, 0, 2, 1, 0, 53}, "", 0},
		{"short ipv4", []byte{0, 0, 0, 0x01, 192, 0, 2, 1, 0}, "", 0},
		{"short domain", []byte{0, 0, 0, 0x03, 12, 'e'}, "", 0},
		{"empty domain", []byte{0, 0, 0, 0x03, 0, 0, 53}, "", 0},
		{"unknown type", []byte{0, 0, 0, 0x02, 1, 2, 3, 4, 0, 53}, "", 0},
		{"too short", []byte{0, 0, 0}, "", 0},
	} {
		target, header, ok := parseSOCKS5Datagram(tc.packet)
		if ok != (tc.target != "") || target != tc.target || header != tc.header {
			t.Errorf("%s: got %q, %d, %v; want %q, %d", tc.name, target, header, ok, tc.target, tc.header)
		}
	}
}

func wireguardKey(t *testing.T) (private, public string) {
	t.Helper()
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		t.Fatal(err)
	}
	pub, err := curve25519.X25519(key, curve25519.Basepoint)
	if err != nil {
		t.Fatal(err)
	}
	return hex.EncodeToString(key), hex.EncodeToString(pub)
}

// fakeWARP is a second WireGuard device on loopback with an echo service behind it (UDP 5353,
// TCP 8080), and the real userspace tunnel dialed to it.
func fakeWARP(t *testing.T) (*tunnel, netip.Addr) {
	t.Helper()
	serverPrivate, serverPublic := wireguardKey(t)
	clientPrivate, clientPublic := wireguardKey(t)
	serverAddr := netip.MustParseAddr("10.9.0.1")

	tun, network, err := netstack.CreateNetTUN([]netip.Addr{serverAddr}, nil, 1280)
	if err != nil {
		t.Fatal(err)
	}
	dev := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))
	t.Cleanup(dev.Close)
	if err := dev.IpcSet("private_key=" + serverPrivate + "\nlisten_port=0\npublic_key=" + clientPublic + "\nallowed_ip=10.9.0.2/32\n"); err != nil {
		t.Fatal(err)
	}
	if err := dev.Up(); err != nil {
		t.Fatal(err)
	}
	state, err := dev.IpcGet()
	if err != nil {
		t.Fatal(err)
	}
	port := ""
	for _, line := range strings.Split(state, "\n") {
		if value, found := strings.CutPrefix(line, "listen_port="); found {
			port = value
		}
	}

	udpService, err := network.ListenUDPAddrPort(netip.AddrPortFrom(serverAddr, 5353))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = udpService.Close() })
	go func() {
		buf := make([]byte, 65535)
		for {
			n, from, err := udpService.ReadFrom(buf)
			if err != nil {
				return
			}
			_, _ = udpService.WriteTo(append([]byte("warp:"), buf[:n]...), from)
		}
	}()
	tcpService, err := network.ListenTCPAddrPort(netip.AddrPortFrom(serverAddr, 8080))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = tcpService.Close() })
	go func() {
		c, err := tcpService.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		_, _ = io.Copy(c, c)
	}()

	warp, err := dialTunnel(&account{
		privHex:    clientPrivate,
		peerPubHex: serverPublic,
		addr4:      netip.MustParseAddr("10.9.0.2"),
		addr6:      netip.MustParseAddr("fd00::2"),
	}, "127.0.0.1:"+port)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(warp.Close)
	return warp, serverAddr
}

// TestSOCKS5UDPThroughWireGuard: SOCKS UDP and TCP both have to reach services behind the tunnel.
func TestSOCKS5UDPThroughWireGuard(t *testing.T) {
	warp, serverAddr := fakeWARP(t)
	var active atomic.Pointer[tunnel]
	active.Store(warp)
	server := socksServer(t, &active)

	_, relay := associate(t, server)
	client := udpClient(t)
	// A datagram above the tunnel MTU has to survive IP fragmentation in both directions.
	for _, payload := range []string{"ping", strings.Repeat("u", 3000)} {
		request := datagram(netip.AddrPortFrom(serverAddr, 5353), payload)
		send(t, client, relay, request)
		if reply := receive(t, client); !bytes.Equal(reply[10:], []byte("warp:"+payload)) {
			t.Fatalf("UDP reply through the tunnel: %d bytes, want %d", len(reply)-10, len(payload)+5)
		}
	}

	connect := append([]byte{0x05, 0x01, 0x00, 0x01}, serverAddr.AsSlice()...)
	c, reply := socksRequest(t, server, binary.BigEndian.AppendUint16(connect, 8080))
	if reply[1] != 0x00 {
		t.Fatalf("CONNECT through the tunnel: REP = 0x%02x", reply[1])
	}
	if _, err := c.Write([]byte("over tcp")); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, len("over tcp"))
	if _, err := io.ReadFull(c, got); err != nil || string(got) != "over tcp" {
		t.Fatalf("TCP echo = %q, %v", got, err)
	}
}
