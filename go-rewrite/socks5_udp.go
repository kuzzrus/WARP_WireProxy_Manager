package main

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

const (
	socksUDPMaxFlows = 256
	// Xray шлёт UDP буферами по 8 КиБ, DNS и QUIC заметно меньше.
	socksUDPBufferSize = 16 << 10
	socksUDPQueueLen   = 64
)

// socksUDPIdleTimeout — var только ради тестов.
var socksUDPIdleTimeout = 2 * time.Minute

// udpAssociation — одна UDP ASSOCIATE (RFC 1928 §7): датаграммы клиента уходят
// в туннель отдельным UDP-соединением на каждую цель.
type udpAssociation struct {
	ctx      context.Context
	relay    *net.UDPConn
	active   *atomic.Pointer[tunnel]
	clientIP netip.Addr
	// client — адрес, с которого пришла первая датаграмма; туда идут ответы.
	client atomic.Pointer[netip.AddrPort]

	mu    sync.Mutex
	flows map[string]*udpFlow
	wg    sync.WaitGroup
}

type udpFlow struct {
	tun *tunnel
	// header — заголовок запроса, его же получает клиент в ответах.
	header []byte
	out    chan []byte
	cancel context.CancelFunc
}

// serveSOCKS5UDP обслуживает ассоциацию, пока открыто управляющее соединение c.
func serveSOCKS5UDP(ctx context.Context, c net.Conn, active *atomic.Pointer[tunnel]) {
	local, localOK := c.LocalAddr().(*net.TCPAddr)
	peer, peerOK := c.RemoteAddr().(*net.TCPAddr)
	if !localOK || !peerOK || active.Load() == nil {
		writeSOCKS5Reply(c, 0x01)
		return
	}
	// Relay слушает только тот адрес, на который пришёл клиент, а не все интерфейсы.
	relay, err := net.ListenUDP("udp", &net.UDPAddr{IP: local.IP, Zone: local.Zone})
	if err != nil {
		writeSOCKS5Reply(c, 0x01)
		return
	}
	defer relay.Close()
	if err := c.SetDeadline(time.Time{}); err != nil {
		return
	}
	bound := relay.LocalAddr().(*net.UDPAddr).AddrPort()
	if err := writeSOCKS5ReplyAddr(c, 0x00, bound); err != nil {
		return
	}

	ctx, cancel := context.WithCancel(ctx)
	a := &udpAssociation{
		ctx:      ctx,
		relay:    relay,
		active:   active,
		clientIP: peer.AddrPort().Addr().Unmap(),
		flows:    make(map[string]*udpFlow),
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		a.readClient()
	}()
	_, _ = io.Copy(io.Discard, c) // конец TCP-соединения — конец ассоциации
	_ = relay.Close()
	<-done
	cancel()
	a.wg.Wait()
}

func (a *udpAssociation) readClient() {
	buf := make([]byte, socksUDPBufferSize)
	for {
		n, from, err := a.relay.ReadFromUDPAddrPort(buf)
		if errors.Is(err, net.ErrClosed) {
			return
		}
		// n == len(buf) — датаграмма обрезана; чужой IP — не наш клиент.
		if err != nil || n == len(buf) || from.Addr().Unmap() != a.clientIP {
			continue
		}
		target, headerLen, ok := parseSOCKS5Datagram(buf[:n])
		if !ok {
			continue
		}
		if known := a.client.Load(); known == nil {
			a.client.Store(&from)
		} else if *known != from {
			continue
		}
		a.send(target, buf[:headerLen], buf[headerLen:n])
	}
}

// send ставит датаграмму в очередь потока цели. Ничего не ждёт: dial с DNS
// идёт в горутине потока и не задерживает остальные цели.
func (a *udpAssociation) send(target string, header, payload []byte) {
	a.mu.Lock()
	defer a.mu.Unlock()
	f := a.flows[target]
	// Демон сменил endpoint: дальше поток идёт через новый туннель.
	if f != nil && f.tun.isRetired() {
		f.cancel()
		delete(a.flows, target)
		f = nil
	}
	if f == nil {
		if len(a.flows) >= socksUDPMaxFlows {
			return
		}
		t := a.active.Load()
		if t == nil || !t.Borrow() {
			return
		}
		ctx, cancel := context.WithCancel(a.ctx)
		f = &udpFlow{tun: t, header: append([]byte(nil), header...), out: make(chan []byte, socksUDPQueueLen), cancel: cancel}
		a.flows[target] = f
		a.wg.Add(1)
		go a.runFlow(ctx, target, f)
	}
	select {
	case f.out <- append([]byte(nil), payload...):
	default: // очередь полна — для UDP это обычная потеря
	}
}

func (a *udpAssociation) runFlow(ctx context.Context, target string, f *udpFlow) {
	defer a.wg.Done()
	defer a.remove(target, f)
	defer f.tun.Release()
	defer f.cancel()

	dialCtx, cancelDial := context.WithTimeout(ctx, socksDialTimeout)
	remote, err := f.tun.tnet.DialContext(dialCtx, "udp", target)
	cancelDial()
	if err != nil {
		return
	}
	if err := remote.SetReadDeadline(time.Now().Add(socksUDPIdleTimeout)); err != nil {
		_ = remote.Close()
		return
	}
	replies := make(chan struct{})
	go func() {
		defer close(replies)
		defer f.cancel() // тишина или ошибка закрывают поток
		a.writeClient(remote, f.header)
	}()
	defer func() {
		_ = remote.Close()
		<-replies
	}()
	for {
		select {
		case <-ctx.Done():
			return
		case p := <-f.out:
			_ = remote.SetReadDeadline(time.Now().Add(socksUDPIdleTimeout))
			if _, err := remote.Write(p); err != nil {
				return
			}
		}
	}
}

func (a *udpAssociation) writeClient(remote net.Conn, header []byte) {
	buf := make([]byte, len(header)+socksUDPBufferSize)
	copy(buf, header)
	for {
		n, err := remote.Read(buf[len(header):])
		if err != nil {
			return
		}
		_ = remote.SetReadDeadline(time.Now().Add(socksUDPIdleTimeout))
		if to := a.client.Load(); to != nil {
			if _, err := a.relay.WriteToUDPAddrPort(buf[:len(header)+n], *to); errors.Is(err, net.ErrClosed) {
				return
			}
		}
	}
}

func (a *udpAssociation) remove(target string, f *udpFlow) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.flows[target] == f {
		delete(a.flows, target)
	}
}

// parseSOCKS5Datagram разбирает заголовок RSV RSV FRAG ATYP ADDR PORT.
// Фрагменты отбрасываются, что RFC 1928 разрешает.
func parseSOCKS5Datagram(b []byte) (target string, headerLen int, ok bool) {
	if len(b) < 5 || b[2] != 0 {
		return "", 0, false
	}
	switch b[3] {
	case 0x01:
		headerLen = 10
	case 0x04:
		headerLen = 22
	case 0x03:
		if b[4] == 0 {
			return "", 0, false
		}
		headerLen = 7 + int(b[4])
	default:
		return "", 0, false
	}
	if len(b) < headerLen {
		return "", 0, false
	}
	var host string
	if b[3] == 0x03 {
		host = string(b[5 : headerLen-2])
	} else {
		host = net.IP(b[4 : headerLen-2]).String()
	}
	port := binary.BigEndian.Uint16(b[headerLen-2 : headerLen])
	return net.JoinHostPort(host, strconv.Itoa(int(port))), headerLen, true
}

func writeSOCKS5ReplyAddr(c net.Conn, rep byte, addr netip.AddrPort) error {
	ip := addr.Addr().Unmap()
	reply := []byte{0x05, rep, 0x00, 0x01}
	if ip.Is6() {
		reply[3] = 0x04
	}
	reply = append(reply, ip.AsSlice()...)
	_, err := c.Write(binary.BigEndian.AppendUint16(reply, addr.Port()))
	return err
}
