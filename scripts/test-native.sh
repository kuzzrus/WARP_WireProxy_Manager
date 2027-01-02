#!/usr/bin/env bash
# Небольшие unit-тесты чистой логики native scanner без root/systemd/network.
# shellcheck disable=SC2034

set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../warp-wireproxy-native.sh
source "$ROOT_DIR/warp-wireproxy-native.sh"

fail() { printf '[FAIL] %s\n' "$1" >&2; exit 1; }
expect_true() { local label="$1"; shift; "$@" || fail "$label"; }
expect_false() { local label="$1"; shift; if "$@"; then fail "$label"; fi; }

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

# Each machine gets its own archive; in particular ARMv7 must never get the ARM64 one.
[[ "$(wireproxy_release_asset armv7l)" == "wireproxy_linux_arm.tar.gz "* ]] || fail "ARMv7 must not select ARM64 asset"
[[ "$(wireproxy_release_asset aarch64)" == "wireproxy_linux_arm64.tar.gz "* ]] || fail "AArch64 asset selection"
[[ "$(wireproxy_release_asset x86_64)" == "wireproxy_linux_amd64.tar.gz "* ]] || fail "AMD64 asset selection"
expect_false "an unknown machine has no asset" wireproxy_release_asset sparc64
for machine in x86_64 aarch64 armv7l i686 riscv64 s390x mips; do
  [[ "$(wireproxy_release_asset "$machine")" =~ ^wireproxy_linux_[a-z0-9]+\.tar\.gz\ [0-9a-f]{64}$ ]] || fail "asset line for $machine"
done

# Only a complete archive with the expected checksum, holding a binary that runs, gets installed.
(
  release="$tmp_dir/release"
  mkdir -p "$release/src" "$release/tmp" "$release/bin"
  printf '%s\n' '#!/bin/sh' 'echo "wireproxy, version test"' > "$release/src/wireproxy"
  tar -czf "$release/good.tar.gz" -C "$release/src" wireproxy
  good_sum="$(sha256sum "$release/good.tar.gz" | cut -d' ' -f1)"
  TMP_DIR="$release/tmp"
  WIREPROXY_INSTALL_PATH="$release/bin/wireproxy"
  PATH="$release/bin:$PATH"
  ASSET_SUM="$good_sum"; DOWNLOAD=full
  uname() { echo x86_64; }
  wireproxy_release_asset() { echo "wireproxy_test.tar.gz $ASSET_SUM"; }
  install_wireproxy_from_go() { return 1; }
  curl() {
    local out="" prev="" arg
    for arg in "$@"; do [[ "$prev" == "-o" ]] && out="$arg"; prev="$arg"; done
    echo "$*" >> "$release/curl.log"
    if [[ "$DOWNLOAD" == "cut" ]]; then
      head -c "$(($(wc -c < "$release/good.tar.gz") / 2))" "$release/good.tar.gz" > "$out"
      return 18
    fi
    cp "$release/good.tar.gz" "$out"
  }
  downloads() { wc -l < "$release/curl.log" | tr -d ' '; }
  nothing_left() {
    [[ -z "$(ls -A "$release/bin")" ]] || fail "$1: nothing may be installed"
    [[ -z "$(ls -A "$TMP_DIR")" ]] || fail "$1: temporary files must be removed"
  }

  DOWNLOAD="cut"
  if install_wireproxy_from_release >/dev/null 2>&1; then fail "a cut download must fail"; fi
  nothing_left "a cut download"
  DOWNLOAD=full; ASSET_SUM="${good_sum//[0-9]/0}"
  if install_wireproxy_from_release >/dev/null 2>&1; then fail "a wrong checksum must fail"; fi
  nothing_left "a wrong checksum"

  # An archive that is intact but does not run here leaves the installed binary alone.
  printf '%s\n' '#!/bin/sh' 'exit 1' > "$release/src/wireproxy"
  tar -czf "$release/good.tar.gz" -C "$release/src" wireproxy
  ASSET_SUM="$(sha256sum "$release/good.tar.gz" | cut -d' ' -f1)"
  echo previous > "$WIREPROXY_INSTALL_PATH"
  if install_wireproxy_from_release >/dev/null 2>&1; then fail "a binary that does not run must not be installed"; fi
  [[ "$(cat "$WIREPROXY_INSTALL_PATH")" == "previous" ]] || fail "a failed install must keep the previous binary"
  rm -f "$WIREPROXY_INSTALL_PATH"
  nothing_left "a binary that does not run"

  printf '%s\n' '#!/bin/sh' 'echo "wireproxy, version test"' > "$release/src/wireproxy"
  tar -czf "$release/good.tar.gz" -C "$release/src" wireproxy
  ASSET_SUM="$(sha256sum "$release/good.tar.gz" | cut -d' ' -f1)"
  : > "$release/curl.log"
  expect_true "a good archive installs" install_wireproxy_from_release 2>/dev/null
  [[ -x "$WIREPROXY_INSTALL_PATH" ]] || fail "the installed binary must be executable"
  cmp -s "$WIREPROXY_INSTALL_PATH" "$release/src/wireproxy" || fail "the installed binary must match the archive"
  grep -qF "$WIREPROXY_RELEASE_BASE/$WIREPROXY_VERSION/wireproxy_test.tar.gz" "$release/curl.log" || fail "the pinned version is downloaded"

  # A binary that runs is kept without a download, a broken one is replaced.
  expect_true "a working binary is enough" ensure_wireproxy_installed 2>/dev/null
  [[ "$(downloads)" == "1" ]] || fail "a working binary must not be downloaded again"
  printf '%s\n' '#!/bin/sh' 'exit 1' > "$WIREPROXY_INSTALL_PATH"
  expect_true "a broken binary is reinstalled" ensure_wireproxy_installed 2>/dev/null
  [[ "$(downloads)" == "2" ]] || fail "a broken binary must be downloaded again"
  cmp -s "$WIREPROXY_INSTALL_PATH" "$release/src/wireproxy" || fail "a broken binary must be replaced"

  # A broken binary earlier in PATH would still be the one that runs.
  mkdir "$release/first"; printf '%s\n' '#!/bin/sh' 'exit 1' > "$release/first/wireproxy"; chmod +x "$release/first/wireproxy"
  PATH="$release/first:$PATH"
  if ensure_wireproxy_installed > "$release/out.log" 2>&1; then fail "a broken binary first in PATH must be an error"; fi
  grep -qF "$release/first/wireproxy" "$release/out.log" || fail "the error must name the broken binary"
)

[[ "$(normalize_code_list 'hel, arn HEL')" == "HEL,ARN" ]] || fail "normalize_code_list"

# A wildcard bind is listed by ss as 0.0.0.0, * or [::], never as a loopback address.
ss() { printf '%s\n' 'LISTEN 0 4096 0.0.0.0:40000 0.0.0.0:*' 'LISTEN 0 4096 *:40001 *:*'; }
expect_true "IPv4 wildcard listener" socks_port_listening 0.0.0.0 40000
expect_true "IPv6 wildcard listener" socks_port_listening '[::]' 40001
expect_false "nothing listens on the wildcard port" socks_port_listening 0.0.0.0 40002
unset -f ss
parse_args --scanner auto --node 'hel,arn' --avoid-country ru --policy-mode strict --stability-probes 7
[[ "$SCANNER:$NODE_ALLOW:$COUNTRY_DENY:$POLICY_MODE:$STABILITY_PROBES" == "auto:HEL,ARN:RU:strict:7" ]] || fail "parse_args scanner/policy"
if (parse_args --ports '' >/dev/null 2>&1); then fail "empty --ports must be rejected"; fi

USE_CUSTOM_ENDPOINTS="1"
CUSTOM_ENDPOINTS=("162.159.192.1:2408" "[2606:4700:103::1]:443")
CANDIDATES_FILE="$tmp_dir/custom-candidates.txt"
generate_endpoint_candidates >/dev/null
[[ "$(paste -sd, "$CANDIDATES_FILE")" == "162.159.192.1:2408,[2606:4700:103::1]:443" ]] || fail "custom endpoints must be exclusive"
USE_CUSTOM_ENDPOINTS="0"; CUSTOM_ENDPOINTS=()

# Эти globals читает endpoint_matches_policy из sourced native-скрипта.
NODE_ALLOW="HEL,ARN"; NODE_DENY=""; COUNTRY_ALLOW="DE,NL"; COUNTRY_DENY="RU"
expect_true "matching endpoint policy" endpoint_matches_policy HEL DE
expect_false "node allowlist" endpoint_matches_policy DME DE
expect_false "country denylist" endpoint_matches_policy HEL RU
expect_false "unknown node under policy" endpoint_matches_policy '' DE
NODE_ALLOW=""; NODE_DENY="DME"; COUNTRY_ALLOW=""; COUNTRY_DENY=""
expect_false "node denylist" endpoint_matches_policy DME DE
expect_true "node denylist fallback" endpoint_matches_policy HEL RU

# The scheduler must not disconnect active SOCKS clients on each health check.
FAKE_WIREPROXY_ACTIVE="1"
FAKE_SOCKS_LISTENING="1"
FAKE_RESTARTS="0"
systemctl() {
  [[ "$1" == "is-active" && "$2" == "--quiet" && "$3" == "wireproxy" ]] || return 1
  [[ "$FAKE_WIREPROXY_ACTIVE" == "1" ]]
}
socks_port_listening() { [[ "$FAKE_SOCKS_LISTENING" == "1" ]]; }
restart_wireproxy() { FAKE_RESTARTS=$((FAKE_RESTARTS + 1)); }
expect_true "healthy wireproxy needs no restart" ensure_wireproxy_ready_for_check
[[ "$FAKE_RESTARTS" == "0" ]] || fail "health check restarted an active wireproxy"
FAKE_SOCKS_LISTENING="0"
expect_true "missing SOCKS listener restarts wireproxy" ensure_wireproxy_ready_for_check
[[ "$FAKE_RESTARTS" == "1" ]] || fail "missing SOCKS listener did not restart wireproxy"
FAKE_SOCKS_LISTENING="1"; FAKE_WIREPROXY_ACTIVE="0"
expect_true "inactive wireproxy restarts" ensure_wireproxy_ready_for_check
[[ "$FAKE_RESTARTS" == "2" ]] || fail "inactive wireproxy did not restart"

# Candidate scanning must run entirely against the disposable scan instance:
# production's wireproxy.service/PROXY_CONF may only change once, from
# apply_best_line, after a winner is already known.
NODE_ALLOW=""; NODE_DENY=""; COUNTRY_ALLOW=""; COUNTRY_DENY=""; POLICY_MODE="prefer"
PROD_RESTARTS=0; PROD_SET_ENDPOINT_CALLS=0
restart_wireproxy() { PROD_RESTARTS=$((PROD_RESTARTS + 1)); }
set_endpoint() { PROD_SET_ENDPOINT_CALLS=$((PROD_SET_ENDPOINT_CALLS + 1)); }
find_wireproxy_bin() { printf '%s' "true"; }
wait_for_socks_port() { return 0; }
curl() { printf 'ip=1.1.1.1\ncolo=HEL\nloc=DE\nwarp=on\n__TIME_TOTAL__=0.100000\n__HTTP_CODE__=200\n'; }
STABILITY_PROBES="1"
CURRENT_SCANNER="native"
TMP_DIR="$tmp_dir"
WG_DIR="$tmp_dir/shadow-scan-wg"
GOOD_ENDPOINTS_FILE="$WG_DIR/warp-endpoints.good"
BAD_ENDPOINTS_FILE="$WG_DIR/warp-endpoints.bad"
PROXY_CONF="$tmp_dir/proxy.conf"
cat > "$PROXY_CONF" <<'CONF'
[Peer]
Endpoint = old.example.com:1111

[Socks5]
BindAddress = 127.0.0.1:40000
CONF
SCAN_PROXY_CONF="$tmp_dir/scan-proxy.conf"
SCAN_PID_FILE="$tmp_dir/scan-wireproxy.pid"
SCAN_SOCKS_PORT="41000"
init_scan_proxy_conf
RESULT_FILE="$tmp_dir/scan-results.tsv"; : > "$RESULT_FILE"
expect_true "shadow candidate probe succeeds" test_endpoint "162.159.192.5:2408"
[[ "$PROD_RESTARTS" == "0" ]] || fail "test_endpoint must not restart production wireproxy"
[[ "$PROD_SET_ENDPOINT_CALLS" == "0" ]] || fail "test_endpoint must not rewrite production PROXY_CONF"
grep -q '^Endpoint = 162.159.192.5:2408' "$SCAN_PROXY_CONF" || fail "scan config must carry the tested candidate"
grep -qx 'ResolveStrategy = ipv4' "$SCAN_PROXY_CONF" || fail "candidates are judged over IPv4, whatever production prefers"
grep -q '^Endpoint = old.example.com:1111' "$PROXY_CONF" || fail "production config must stay untouched while scanning"
best_line="$(pick_best_line "$RESULT_FILE")"
[[ -n "$best_line" ]] || fail "shadow probe did not produce a winning candidate"
apply_best_line "$best_line"
[[ "$PROD_RESTARTS" == "1" ]] || fail "apply_best_line must restart production exactly once"
[[ "$PROD_SET_ENDPOINT_CALLS" == "1" ]] || fail "apply_best_line must write the winner into production exactly once"

# Candidates are probed at the same time, and the best of them wins, not the first that works.
(
  RACE_JOBS=8; MEMINFO_FILE=/dev/null; ss() { :; }
  curl() {
    case "$(grep '^Endpoint' "$SCAN_PROXY_CONF")" in
      *192.1:2408) printf 'warp=on\n__TIME_TOTAL__=0.900000\n__HTTP_CODE__=200\n' ;;
      *192.2:2408) return 28 ;;
      *) printf 'warp=on\n__TIME_TOTAL__=0.100000\n__HTTP_CODE__=200\n' ;;
    esac
  }
  USE_CUSTOM_ENDPOINTS=1; CUSTOM_ENDPOINTS=("162.159.192.1:2408" "162.159.192.2:2408" "162.159.192.3:2408")
  RESULT_FILE="$tmp_dir/race-results.tsv"; CANDIDATES_FILE="$tmp_dir/race-candidates.txt"
  APPLIED=""; set_endpoint() { APPLIED="$APPLIED$1"; }
  PROD_RESTARTS=0
  select_best_endpoint_native >/dev/null 2>&1 || fail "endpoint race"
  [[ "$APPLIED" == "162.159.192.3:2408" ]] || fail "the race must apply the best candidate once, got '$APPLIED'"
  [[ "$PROD_RESTARTS" == "1" ]] || fail "a race restarts production once"
  grep -q '^162.159.192.1:2408' "$GOOD_ENDPOINTS_FILE" || fail "every working candidate is remembered as good"
  grep -q '^162.159.192.3:2408' "$GOOD_ENDPOINTS_FILE" || fail "the winner is remembered as good"
  grep -q '^162.159.192.2:2408' "$BAD_ENDPOINTS_FILE" || fail "a silent candidate is remembered as bad"
  [[ -z "$(ls -A "$TMP_DIR/race")" ]] || fail "probe directories are removed after each wave"
)

# When nothing answers the server itself is likely offline: no endpoint may be written off for that.
(
  RACE_JOBS=8; MEMINFO_FILE=/dev/null; ss() { :; }
  curl() { return 28; }
  USE_CUSTOM_ENDPOINTS=1; CUSTOM_ENDPOINTS=("162.159.192.1:2408" "162.159.192.2:2408")
  RESULT_FILE="$tmp_dir/offline-results.tsv"; CANDIDATES_FILE="$tmp_dir/offline-candidates.txt"
  BAD_ENDPOINTS_FILE="$tmp_dir/offline.bad"; : > "$BAD_ENDPOINTS_FILE"
  if (select_best_endpoint_native) >/dev/null 2>&1; then fail "a race with no answer must fail"; fi
  [[ ! -s "$BAD_ENDPOINTS_FILE" ]] || fail "an outage must not mark endpoints as bad"
)

# A current endpoint that wins again and answers again is not restarted: that would only drop connections.
(
  CHECK_ONLY=1; service_switched_off() { return 1; }
  get_current_endpoint() { printf '%s' '162.159.192.3:2408'; }
  probe_warp() { return 0; }
  APPLIED=""; set_endpoint() { APPLIED="$APPLIED$1"; }
  PROD_RESTARTS=0
  winner=$'162.159.192.3:2408\tOK\t0.100000\t1.1.1.1\tHEL\tDE\ton\t0\t1\tMATCH\tnative'
  apply_best_line "$winner" >/dev/null 2>&1 || fail "keeping the current endpoint"
  [[ "$PROD_RESTARTS:$APPLIED" == "0:" ]] || fail "a current endpoint that answers again is left running"
  probe_warp() { return 1; }
  apply_best_line "$winner" >/dev/null 2>&1 || fail "restarting the current endpoint"
  [[ "$PROD_RESTARTS" == "1" ]] || fail "a current endpoint that stays silent is restarted"
)

# A live tunnel that came back while another endpoint won the race stays, but only after a one-off outage.
(
  CHECK_ONLY=1; service_switched_off() { return 1; }
  WG_DIR="$tmp_dir/kept-wg"; mkdir -p "$WG_DIR"
  get_current_endpoint() { printf '%s' '162.159.192.1:2408'; }
  quick_warp_check() { echo "$QUICK_CHECK_RETRIES" > "$WG_DIR/attempts"; return "$LIVE_RC"; }
  APPLIED=0; set_endpoint() { APPLIED=$((APPLIED + 1)); }
  PROD_RESTARTS=0
  winner=$'162.159.192.3:2408\tOK\t0.100000\t1.1.1.1\tHEL\tDE\ton\t0\t1\tMATCH\tnative'
  RESULT_FILE="$tmp_dir/kept-results.tsv"
  silent=$'162.159.192.1:2408\tFAIL\tcurl_rc=28\t-\t-\t-\t-\t100\t0\t-\tnative'
  lossy=$'162.159.192.1:2408\tOK\t0.100000\t1.1.1.1\tHEL\tDE\ton\t20\t1\tMATCH\tnative'
  printf '%s\n' "$silent" "$winner" > "$RESULT_FILE"
  repair() { LIVE_TUNNEL_KEPT=0; apply_best_line "$winner" >/dev/null 2>&1 || fail "$1"; }
  LIVE_RC=0; repair "keeping a recovered tunnel"
  [[ "$PROD_RESTARTS:$APPLIED:$LIVE_TUNNEL_KEPT" == "0:0:1" ]] || fail "a recovered tunnel is neither moved nor restarted"
  [[ "$(cat "$WG_DIR/attempts")" == "1" ]] || fail "a recovered tunnel answers at once, a dead one must not be waited for twice"
  repair "replacing an endpoint that failed again"
  [[ "$PROD_RESTARTS:$APPLIED:$LIVE_TUNNEL_KEPT" == "1:1:0" ]] || fail "the same endpoint failing again is replaced"
  touch -d '5 hours ago' "$WG_DIR/warp-endpoint.kept"
  repair "replacing an endpoint that failed again hours later"
  [[ "$PROD_RESTARTS:$LIVE_TUNNEL_KEPT" == "2:0" ]] || fail "a second failure within 6 hours replaces the endpoint"
  touch -d '7 hours ago' "$WG_DIR/warp-endpoint.kept"
  repair "keeping after 6 hours"
  [[ "$PROD_RESTARTS:$LIVE_TUNNEL_KEPT" == "2:1" ]] || fail "after 6 hours the endpoint is kept again"
  printf '%s\n' 10.0.0.1:2408 > "$WG_DIR/warp-endpoint.kept"
  repair "keeping another endpoint"
  [[ "$PROD_RESTARTS:$LIVE_TUNNEL_KEPT" == "2:1" ]] || fail "the mark of another endpoint does not count"
  rm -f "$WG_DIR/warp-endpoint.kept"; printf '%s\n' "$lossy" "$winner" > "$RESULT_FILE"
  repair "replacing a lossy endpoint"
  [[ "$PROD_RESTARTS:$LIVE_TUNNEL_KEPT" == "3:0" ]] || fail "an endpoint that answered worse than the winner is replaced"
  printf '%s\n' $'162.159.192.1:2408\tUNSTABLE\t0.100000\t1.1.1.1\tHEL\tDE\ton\t40\t0\t-\tnative' "$winner" > "$RESULT_FILE"
  repair "replacing an unstable endpoint"
  [[ "$PROD_RESTARTS:$LIVE_TUNNEL_KEPT" == "4:0" ]] || fail "an endpoint the race found unstable is replaced"
  printf '%s\n' "$silent" "$winner" > "$RESULT_FILE"; LIVE_RC=1; repair "replacing a silent tunnel"
  [[ "$PROD_RESTARTS:$APPLIED:$LIVE_TUNNEL_KEPT" == "5:5:0" ]] || fail "a tunnel still silent is replaced"
  [[ ! -e "$WG_DIR/warp-endpoint.kept" ]] || fail "no mark for a tunnel that was replaced"
)

# A tunnel that answers but loses requests on two checks in a row is restarted.
(
  WG_DIR="$tmp_dir/loss-wg"; mkdir -p "$WG_DIR"
  CHECK_ONLY=1; STOPPED=0; EP=162.159.192.1:2408
  service_switched_off() { [[ "$STOPPED" == "1" ]]; }
  get_current_endpoint() { printf '%s' "$EP"; }
  curl() { ASKED=$((ASKED + 1)); [[ " $LOSE " != *" $ASKED "* ]]; }
  PROD_RESTARTS=0; STOP_ON_RESTART=0
  restart_wireproxy() { PROD_RESTARTS=$((PROD_RESTARTS + 1)); STOPPED="$STOP_ON_RESTART"; }
  # $1: which of the requests of this check are lost; $2: restarts so far; $3: what that shows.
  check() {
    LOSE="$1"; ASKED=0
    restart_if_lossy >/dev/null 2>&1 || fail "$3"
    [[ "$PROD_RESTARTS" == "$2" ]] || fail "$3"
  }
  later() { touch -d "$1 ago" "$WG_DIR/warp-loss.restarted"; }
  lossy="1 2 3"
  check "2 9" 0 "two lost requests out of ten are no loss"
  [[ "$ASKED" == "10" ]] || fail "a clean check sends all its requests"
  check "$lossy" 0 "one lossy check does not restart"
  [[ "$ASKED" == "3" ]] || fail "three lost requests end the probing"
  check "" 0 "a clean check"
  check "$lossy" 0 "a clean check between two lossy ones starts over"
  check "$lossy" 1 "two lossy checks in a row restart"
  [[ "$(cat "$WG_DIR/warp-loss.restarted")" == "60" ]] || fail "a restart that helped waits an hour"
  check "$lossy" 1 "no second restart within the hour"
  check "$lossy" 1 "however often the loss is seen"
  later '2 hours'
  check "$lossy" 1 "after the hour the loss has to be seen twice again"
  check "1 2 3 4 5 6" 2 "and then restarts again"
  [[ "$(cat "$WG_DIR/warp-loss.restarted")" == "360" ]] || fail "loss right after a restart means it did not help"
  later '2 hours'; check "$lossy" 2 "no restart two hours after one that did not help"; check "$lossy" 2 "still none"
  later '7 hours'; check "$lossy" 2 "seen once"
  STOP_ON_RESTART=1; check "1 2 3 4 5 6" 3 "six hours later it tries again"
  [[ "$(cat "$WG_DIR/warp-loss.restarted")" == "60" ]] || fail "a stop after the restart is not a restart that did not help"
  STOPPED=0; STOP_ON_RESTART=0
  later '7 hours'; check "$lossy" 3 "seen once on this endpoint"
  EP=162.159.192.3:2408; check "$lossy" 3 "another endpoint has to be seen lossy twice itself"
  touch -d '2 hours ago' "$WG_DIR/warp-loss.seen"; check "$lossy" 3 "a loss seen hours ago does not count"
  STOPPED=1; rm -f "$WG_DIR/warp-loss.seen"; check "$lossy" 3 "a service stopped during the probes"
  [[ ! -e "$WG_DIR/warp-loss.seen" ]] || fail "a stopped service leaves no trace of loss"
  STOPPED=0; rm -f "$WG_DIR/warp-loss.restarted"; mkdir "$WG_DIR/warp-loss.restarted"; later '7 hours'
  check "$lossy" 3 "seen once"; check "$lossy" 3 "no restart that could not be recorded"
)

# A probe wireproxy that outlives a killed run must hold neither its lock nor the one of the cron wrapper.
if [[ "$OSTYPE" == linux* ]]; then
(
  orphan_dir="$tmp_dir/orphan"; mkdir -p "$orphan_dir"
  : > "$orphan_dir/scan-proxy.conf"
  printf '%s\n' '#!/usr/bin/env bash' 'exec tail -f "$2"' > "$orphan_dir/wireproxy"
  chmod +x "$orphan_dir/wireproxy"
  cat > "$orphan_dir/run.sh" <<'SH'
source "$1"
TMP_DIR="$2"; SCAN_PROXY_CONF="$2/scan-proxy.conf"; SCAN_PID_FILE="$2/scan-wireproxy.pid"
INTERNAL_LOCK_FILE="$2/native.lock"
find_wireproxy_bin() { printf '%s' "$TMP_DIR/wireproxy"; }
wait_for_socks_port() { return 0; }
acquire_internal_lock
if flock -n "$INTERNAL_LOCK_FILE" true; then exit 1; fi
restart_scan_wireproxy
: > "$TMP_DIR/started"
kill -9 $$
SH
  trap 'kill "$(cat "$orphan_dir/scan-wireproxy.pid" 2>/dev/null)" 2>/dev/null || true' EXIT
  flock -n "$orphan_dir/check.lock" bash "$orphan_dir/run.sh" "$ROOT_DIR/warp-wireproxy-native.sh" "$orphan_dir" > "$orphan_dir/out.log" 2>&1 || true
  [[ -e "$orphan_dir/started" ]] || { cat "$orphan_dir/out.log" >&2; fail "the killed run did not start its probe"; }
  orphan="$(cat "$orphan_dir/scan-wireproxy.pid")"
  is_probe() { tr '\0' ' ' < "/proc/$orphan/cmdline" 2>/dev/null | grep -q '^tail '; }
  for ((i = 0; i < 50; i++)); do if is_probe; then break; fi; sleep 0.1; done
  expect_true "the probe outlives the killed run" is_probe
  expect_true "an orphaned probe must not hold the internal lock" flock -n "$orphan_dir/native.lock" true
  expect_true "an orphaned probe must not hold the lock of the cron wrapper" flock -n "$orphan_dir/check.lock" true
)

# The next run removes what killed runs left, and nothing else.
(
  prefix="$tmp_dir/stale-run"
  probes=()
  trap 'kill ${probes[@]+"${probes[@]}"} 2>/dev/null || true' EXIT
  # $1: directory, $2: file the process has on its command line.
  start_probe() {
    : > "$2"
    tail -f "$2" > /dev/null 2>&1 &
    probes+=("$!")
    echo "$!" > "$1/scan-wireproxy.pid"
    for ((i = 0; i < 50; i++)); do if grep -qaF -- "$2" "/proc/$!/cmdline"; then break; fi; sleep 0.1; done
  }
  dead="$(bash -c 'echo $$')"
  mkdir -p "$prefix.dead/race/0" "$prefix.reused" "$prefix.live" "$prefix.own" "$prefix.young" "$prefix.old" "$tmp_dir/linked"
  for name in dead reused; do echo "$dead" > "$prefix.$name/owner.pid"; done
  echo "$$" > "$prefix.live/owner.pid"
  echo "$dead" > "$prefix.own/owner.pid"; echo "$dead" > "$tmp_dir/linked/owner.pid"
  ln -s "$tmp_dir/linked" "$prefix.link"
  start_probe "$prefix.dead" "$prefix.dead/scan-proxy.conf"
  start_probe "$prefix.dead/race/0" "$prefix.dead/race/0/scan-proxy.conf"
  start_probe "$prefix.live" "$prefix.live/scan-proxy.conf"
  # The recorded number now belongs to a process that has nothing to do with the directory.
  start_probe "$prefix.reused" "$tmp_dir/unrelated"
  touch -d '2 hours ago' "$prefix.old"
  TMP_DIR="$prefix.own"
  reap_stale_runs "$prefix" 2> "$tmp_dir/reap.log" || fail "reaping stale runs"
  for i in 0 1; do expect_false "a probe of a killed run is stopped" kill -0 "${probes[$i]}" 2>/dev/null; done
  for i in 2 3; do expect_true "other processes keep running" kill -0 "${probes[$i]}"; done
  for name in dead reused old; do [[ ! -e "$prefix.$name" ]] || fail "the $name directory must be removed"; done
  for name in live own young; do [[ -d "$prefix.$name" ]] || fail "the $name directory must stay"; done
  [[ -L "$prefix.link" && -e "$tmp_dir/linked/owner.pid" ]] || fail "a symbolic link must be left alone"
  [[ "$(wc -l < "$tmp_dir/reap.log" | tr -d ' ')" == "1" ]] || fail "one line reports what was removed"
  reap_stale_runs "$prefix" 2> "$tmp_dir/reap.log" || fail "reaping with nothing to remove"
  [[ ! -s "$tmp_dir/reap.log" ]] || fail "nothing to remove, nothing to report"
)
fi

# The first candidates are raced together, so they include random ones next to the cached and known.
(
  USE_CUSTOM_ENDPOINTS=0; SCAN_COUNT=25; RACE_RANDOM=6
  CANDIDATES_FILE="$tmp_dir/order.txt"
  GOOD_ENDPOINTS_FILE="$tmp_dir/order.good"; BAD_ENDPOINTS_FILE="$tmp_dir/order.bad"
  for i in 1 2 3 4 5; do printf '10.0.0.%s:2408\t0.%s\tHEL\tDE\t1\t0\t1\tnative\n' "$i" "$i"; done > "$GOOD_ENDPOINTS_FILE"
  get_current_endpoint() { printf '%s' '10.0.0.99:2408'; }
  generate_endpoint_candidates >/dev/null 2>&1
  [[ "$(sed -n '1,4p' "$CANDIDATES_FILE" | paste -sd,)" == "10.0.0.99:2408,10.0.0.1:2408,10.0.0.2:2408,10.0.0.3:2408" ]] || fail "current and three best cached come first"
  [[ "$(sed -n '5,10p' "$CANDIDATES_FILE" | grep -c -e cloudflareclient -e '^162\.159\.' -e '^188\.114\.')" == "6" ]] || fail "then the known endpoints"
  [[ "$(sed -n '11,16p' "$CANDIDATES_FILE" | grep -vc '^10\.0\.0\.')" == "6" ]] || fail "then random ones"
  [[ "$(sed -n '17,18p' "$CANDIDATES_FILE" | paste -sd,)" == "10.0.0.4:2408,10.0.0.5:2408" ]] || fail "the rest of the cache follows"
  [[ "$(wc -l < "$CANDIDATES_FILE" | tr -d ' ')" == "37" ]] || fail "--scan-count random candidates in all"
)

# A small server probes fewer candidates at a time.
(
  MEMINFO_FILE="$tmp_dir/meminfo"
  for pair in '1200000:8' '200000:4' '10000:1'; do
    printf 'MemAvailable:    %s kB\n' "${pair%:*}" > "$MEMINFO_FILE"
    [[ "$(race_jobs)" == "${pair#*:}" ]] || fail "race_jobs with ${pair%:*} kB available"
  done
)

# Only the default ten minute schedule of older installs is rewritten.
(
  CRON_FILE="$tmp_dir/cron-default"
  old='root flock -n /var/lock/warpwp-check.lock /usr/local/bin/warp-wireproxy-native.sh --check --scan-count 25 --enough-good 1 >> /var/log/warp-check.log 2>&1'
  printf '%s\n' 'SHELL=/bin/bash' '' "*/10 * * * * $old" > "$CRON_FILE"
  speed_up_schedule >/dev/null 2>&1 || fail "schedule migration"
  grep -qxF "*/2 * * * * $old" "$CRON_FILE" || fail "the default ten minute schedule becomes two minutes"
  grep -qx 'SHELL=/bin/bash' "$CRON_FILE" || fail "the rest of the cron file stays"
  staged=("$tmp_dir"/cron-default*)
  [[ "${#staged[@]}" == "1" ]] || fail "no staged copies are left behind"
  # Rewritten once: ten minutes set back by hand afterwards stays.
  sed -i 's#^\*/2 #*/10 #' "$CRON_FILE"
  speed_up_schedule >/dev/null 2>&1 || fail "schedule set back by hand"
  grep -qxF "*/10 * * * * $old" "$CRON_FILE" || fail "a schedule set back by hand is left alone"
  for own in "*/30 * * * * $old" '*/10 * * * * root /usr/local/bin/something-else.sh' \
    '*/10 * * * * root /usr/local/bin/warp-wireproxy-native.sh --check --scan-count 25 --avoid-node DME'; do
    printf '%s\n' "$own" > "$CRON_FILE"
    speed_up_schedule >/dev/null 2>&1 || fail "schedule of the user's own"
    grep -qxF "$own" "$CRON_FILE" || fail "a schedule of the user's own is left alone"
  done
)

# The old check lock path is replaced once in the cron file and the timer unit, nothing else changes.
(
  CRON_FILE="$tmp_dir/lock-cron"; TIMER_SERVICE_FILE="$tmp_dir/lock-check.service"
  reloads=0; systemctl() { [[ "$*" == "daemon-reload" ]] || return 1; reloads=$((reloads + 1)); }
  tail_args='/usr/local/bin/warp-wireproxy-native.sh --check --scan-count 25 --avoid-node DME >> /var/log/warp-check.log 2>&1'
  old="flock -n /var/lock/warpwp-check.lock $tail_args"; new="flock -n -o /var/lib/warpwp/check.lock $tail_args"
  cron_file() { printf '%s\n' 'SHELL=/bin/bash' '# /var/lock/warpwp-check.lock' '' "*/7 * * * * root $1"; }
  unit_file() { printf '%s\n' '[Service]' 'Type=oneshot' "ExecStart=/bin/bash -lc '/usr/bin/$1'" 'Nice=10'; }
  migrate() { migrate_scheduler_lock >/dev/null 2>&1 || fail "$1"; }
  migrate "no scheduler files at all"
  cron_file "$old" > "$CRON_FILE"; cron_file "$new" > "$CRON_FILE.expected"
  migrate "lock path in the cron file"
  cmp -s "$CRON_FILE" "$CRON_FILE.expected" || fail "only the lock of the cron line changes"
  [[ "$reloads" == "0" ]] || fail "a cron file needs no daemon-reload"
  unit_file "$old" > "$TIMER_SERVICE_FILE"; unit_file "$new" > "$TIMER_SERVICE_FILE.expected"
  migrate "lock path in the timer unit"
  cmp -s "$TIMER_SERVICE_FILE" "$TIMER_SERVICE_FILE.expected" || fail "only the lock of the timer unit changes"
  [[ "$reloads" == "1" ]] || fail "a changed unit needs one daemon-reload"
  # mv would give the file a new modification time.
  touch -d '2 hours ago' "$CRON_FILE" "$TIMER_SERVICE_FILE"
  migrate "already migrated files"
  [[ -z "$(find "$CRON_FILE" "$TIMER_SERVICE_FILE" -mmin -60)" ]] || fail "migrated files must not be rewritten"
  [[ "$reloads" == "1" ]] || fail "nothing changed, nothing to reload"
  staged=("$tmp_dir"/lock-c*)
  [[ "${#staged[@]}" == "4" ]] || fail "no staged copies are left behind"
  # The switch to two minutes knows the new form as well.
  line='root flock -n -o /var/lib/warpwp/check.lock /usr/local/bin/warp-wireproxy-native.sh --check --scan-count 25 --enough-good 1'
  printf '%s\n' "*/10 * * * * $line" > "$CRON_FILE"
  speed_up_schedule >/dev/null 2>&1 || fail "schedule migration of the new form"
  grep -qxF "*/2 * * * * $line" "$CRON_FILE" || fail "the new form becomes two minutes too"
)

# The lock directory belongs to this user alone; an existing one keeps its mode.
if [[ "$OSTYPE" == linux* ]]; then
(
  expect_true "lock directory" ensure_lock_dir "$tmp_dir/locks"
  [[ "$(stat -c %a "$tmp_dir/locks")" == "700" ]] || fail "a new lock directory is private"
  mkdir "$tmp_dir/shared-locks"; chmod 755 "$tmp_dir/shared-locks"
  expect_true "existing lock directory" ensure_lock_dir "$tmp_dir/shared-locks"
  [[ "$(stat -c %a "$tmp_dir/shared-locks")" == "755" ]] || fail "an existing directory keeps its mode"
  ln -s "$tmp_dir/locks" "$tmp_dir/linked-locks"
  expect_false "a symbolic link is no lock directory" ensure_lock_dir "$tmp_dir/linked-locks" 2>/dev/null
  : > "$tmp_dir/lock-plain-file"
  expect_false "a file is no lock directory" ensure_lock_dir "$tmp_dir/lock-plain-file" 2>/dev/null
)
fi

# A rollback that fails must not cancel the other steps of the exit trap or change the exit code.
set +e
(
  # shellcheck source=../warp-wireproxy-native.sh
  source "$ROOT_DIR/warp-wireproxy-native.sh"
  RUN_DIR_PREFIX="$tmp_dir/cleanup-run"
  TMP_DIR="$(mktemp -d "$RUN_DIR_PREFIX.XXXXXX")"
  printf '%s\n' "$TMP_DIR" > "$tmp_dir/cleanup-dir"
  rollback_registration_transaction() { return 1; }
  rollback_install_transaction() { echo install >> "$tmp_dir/cleanup-calls"; }
  rollback_scan_transaction() { echo scan >> "$tmp_dir/cleanup-calls"; }
  trap cleanup EXIT
  exit 3
)
cleanup_rc=$?
set -e
[[ "$cleanup_rc" == "3" ]] || fail "the exit trap must keep the exit code, got $cleanup_rc"
[[ "$(paste -sd, "$tmp_dir/cleanup-calls")" == "install,scan" ]] || fail "the other rollbacks run after a failed one"
[[ ! -e "$(cat "$tmp_dir/cleanup-dir")" ]] || fail "the temporary directory is removed after a failed rollback"

# A working current endpoint is kept in a repair unless another one lost fewer probes.
(
  CHECK_ONLY=1; POLICY_MODE=prefer
  get_current_endpoint() { printf '%s' '162.159.192.1:2408'; }
  results="$tmp_dir/keep.tsv"
  row='%s\tOK\t%s\t-\tHEL\tDE\ton\t%s\t1\tMATCH\tnative\n'
  # shellcheck disable=SC2059
  printf "$row" 162.159.192.2:2408 0.1 0 162.159.192.1:2408 0.9 0 > "$results"
  [[ "$(pick_best_line "$results" | cut -f1)" == "162.159.192.1:2408" ]] || fail "a current endpoint without loss is kept over a faster one"
  CHECK_ONLY=0
  [[ "$(pick_best_line "$results" | cut -f1)" == "162.159.192.2:2408" ]] || fail "an install takes the fastest"
  CHECK_ONLY=1
  # shellcheck disable=SC2059
  printf "$row" 162.159.192.2:2408 0.9 0 162.159.192.1:2408 0.1 20 > "$results"
  [[ "$(pick_best_line "$results" | cut -f1)" == "162.159.192.2:2408" ]] || fail "a lossy current endpoint gives way"
)

# The race ends early: with a current endpoint that answers, and on a small server after two short waves.
(
  RACE_JOBS=2; ENOUGH_GOOD=10; MEMINFO_FILE=/dev/null; ss() { :; }
  curl() { printf 'warp=on\n__TIME_TOTAL__=0.100000\n__HTTP_CODE__=200\n'; }
  apply_best_line() { :; }
  USE_CUSTOM_ENDPOINTS=1
  CUSTOM_ENDPOINTS=(162.159.192.{1..6}:2408)
  RESULT_FILE="$tmp_dir/early-results.tsv"; CANDIDATES_FILE="$tmp_dir/early-candidates.txt"
  CHECK_ONLY=1; get_current_endpoint() { printf '%s' '162.159.192.1:2408'; }
  select_best_endpoint_native > "$tmp_dir/early.log" 2>&1 || fail "race with a working current endpoint"
  grep -q 'Проверено кандидатов: 2 из 6' "$tmp_dir/early.log" || fail "a current endpoint without loss ends the race"
  CHECK_ONLY=0; ENOUGH_GOOD=1; RACE_JOBS=8
  MEMINFO_FILE="$tmp_dir/small.meminfo"; printf 'MemAvailable: 10000 kB\n' > "$MEMINFO_FILE"
  select_best_endpoint_native > "$tmp_dir/early.log" 2>&1 || fail "race on a small server"
  grep -q 'Проверено кандидатов: 2 из 6' "$tmp_dir/early.log" || fail "a small server stops after two waves"
)

RESULT_FILE="$tmp_dir/results.tsv"
printf '%s\n' \
  $'fast-fallback:2408\tOK\t0.050000\t1.1.1.1\tDME\tRU\ton\t0\t1\tMISMATCH\tnative' \
  $'stable-match:2408\tOK\t0.200000\t1.1.1.1\tHEL\tDE\ton\t20\t1\tMATCH\tnative' \
  $'best-match:2408\tOK\t0.300000\t1.1.1.1\tARN\tSE\ton\t0\t1\tMATCH\tnative' > "$RESULT_FILE"
POLICY_MODE="strict"
[[ "$(pick_best_line "$RESULT_FILE" | cut -f1)" == "best-match:2408" ]] || fail "policy match is selected before fallback"
grep 'MISMATCH' "$RESULT_FILE" > "$tmp_dir/fallback-only.tsv"
[[ -z "$(pick_best_line "$tmp_dir/fallback-only.tsv")" ]] || fail "strict policy rejects fallback"
POLICY_MODE="prefer"
[[ "$(pick_best_line "$tmp_dir/fallback-only.tsv" | cut -f1)" == "fast-fallback:2408" ]] || fail "prefer policy fallback"

FAKE_CURL_STATE_FILE="$tmp_dir/curl-state"
FAKE_CURL_MODE="stable"
curl() {
  local n=0
  [[ -f "$FAKE_CURL_STATE_FILE" ]] && n="$(cat "$FAKE_CURL_STATE_FILE")"
  n=$((n + 1)); printf '%s' "$n" > "$FAKE_CURL_STATE_FILE"
  if [[ "$FAKE_CURL_MODE" == "torn" && "$n" -ge 3 ]]; then
    printf '__TIME_TOTAL__=8.000000\n__HTTP_CODE__=000\n'
  else
    printf 'warp=on\n__TIME_TOTAL__=0.100000\n__HTTP_CODE__=200\n'
  fi
}
STABILITY_PROBES="5"
expect_true "stable probe series" stability_check 0.100000
[[ "$LAST_STABILITY_LOSS:$LAST_STABILITY_TORN" == "0:0" ]] || fail "stable probe metrics"
: > "$FAKE_CURL_STATE_FILE"; FAKE_CURL_MODE="torn"
expect_false "trailing teardown" stability_check 0.100000
[[ "$LAST_STABILITY_LOSS:$LAST_STABILITY_TORN" == "40:1" ]] || fail "teardown metrics"

QUICK_CHECK_RETRY_DELAY="0"
curl() {
  printf 'warp=on\n__TIME_TOTAL__=0.100000\n__HTTP_CODE__=200\n'
  return 56
}
expect_false "partial curl output must not pass WARP check" quick_warp_check

# A single transient failure must not be treated as a dead tunnel: the
# scheduler used to skip straight to a full endpoint rescan (and several
# forced wireproxy restarts) on one bad probe.
FAKE_QUICK_RETRY_STATE="$tmp_dir/quick-retry-state"
curl() {
  local n=0
  [[ -f "$FAKE_QUICK_RETRY_STATE" ]] && n="$(cat "$FAKE_QUICK_RETRY_STATE")"
  n=$((n + 1)); printf '%s' "$n" > "$FAKE_QUICK_RETRY_STATE"
  if [[ "$n" -eq 1 ]]; then
    return 28
  fi
  printf 'ip=1.1.1.1\ncolo=HEL\nloc=DE\nwarp=on\n__TIME_TOTAL__=0.100000\n__HTTP_CODE__=200\n'
}
get_current_endpoint() { printf '%s' ''; }
expect_true "quick check recovers after one transient failure" quick_warp_check
[[ "$(cat "$FAKE_QUICK_RETRY_STATE")" == "2" ]] || fail "quick check must retry before giving up"

WG_DIR="$tmp_dir/wireguard"
GOOD_ENDPOINTS_FILE="$WG_DIR/warp-endpoints.good"
BAD_ENDPOINTS_FILE="$WG_DIR/warp-endpoints.bad"
remember_good_endpoint "162.159.192.1:2408" "0.123000" "HEL" "DE" "20" "1" "warpscout"
cache_line="$(cat "$GOOD_ENDPOINTS_FILE")"
[[ "$(awk -F'\t' '{print NF}' <<< "$cache_line")" == "8" ]] || fail "extended good-cache columns"
[[ "$(awk -F'\t' '{print $6":"$7":"$8}' <<< "$cache_line")" == "20:1:warpscout" ]] || fail "extended good-cache metrics"

if [[ -n "${WARPWP_TEST_PYTHON_BIN:-}" ]]; then
  python3() {
    local arg; local -a converted=()
    for arg in "$@"; do
      if [[ "$arg" == /* ]] && command -v cygpath >/dev/null 2>&1; then converted+=("$(cygpath -w "$arg")")
      else converted+=("$arg"); fi
    done
    "$WARPWP_TEST_PYTHON_BIN" "${converted[@]}"
  }
fi

if [[ "${WARPWP_SKIP_PYTHON_TEST:-0}" != "1" ]]; then
  ACCOUNT_JSON="$tmp_dir/raw-account.json"
  PRIVATE_KEY_FILE="$tmp_dir/private.key"
  WARPSCOUT_ACCOUNT_FILE="$tmp_dir/warpscout-account.json"
  printf '%s\n' 'private-key-value' > "$PRIVATE_KEY_FILE"
  cat > "$ACCOUNT_JSON" <<'JSON'
{"id":"device-id","token":"device-token","config":{"peers":[{"public_key":"peer-key-value"}]}}
JSON
  prepare_warpscout_account
  python3 - "$WARPSCOUT_ACCOUNT_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding='utf-8') as fh:
    data = json.load(fh)
assert data == {
    'private_key': 'private-key-value',
    'peer_public_key': 'peer-key-value',
}
PY

  printf '%s\n' '{}' > "$ACCOUNT_JSON"
  WARPSCOUT_ACCOUNT_FILE="$tmp_dir/invalid-warpscout-account.json"
  if prepare_warpscout_account 2>/dev/null; then fail "invalid account adapter must fail"; fi
  [[ -z "$WARPSCOUT_ACCOUNT_FILE" && ! -e "$tmp_dir/invalid-warpscout-account.json" ]] || fail "failed account adapter cleanup"

  printf '%s\n' '{"config":{"peers":[{"public_key":"peer-key-value"}]}}' > "$ACCOUNT_JSON"
  WARPSCOUT_ACCOUNT_FILE="$tmp_dir/integration-account.json"
  WARPSCOUT_BIN="$tmp_dir/warpscout"
  export WARPWP_FAKE_ARGS="$tmp_dir/warpscout-args"
  cat > "$WARPSCOUT_BIN" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$WARPWP_FAKE_ARGS"
printf '%s\n' '162.159.192.9:2408'
SH
  chmod +x "$WARPSCOUT_BIN"
  get_current_endpoint() { printf '%s' '162.159.192.1:2408'; }
  test_endpoint() {
    LAST_POLICY_MATCH="1"
    printf '%s\tOK\t0.123000\t1.1.1.1\tHEL\tDE\ton\t0\t1\tMATCH\twarpscout\n' "$1" >> "$RESULT_FILE"
  }
  APPLIED_LINE=""
  apply_best_line() { APPLIED_LINE="$1"; }
  SCAN_COUNT="25"; WARPSCOUT_JOBS="4"; STABILITY_PROBES="7"
  NODE_ALLOW="HEL,ARN"; NODE_DENY=""; COUNTRY_ALLOW=""; COUNTRY_DENY=""
  USE_CUSTOM_ENDPOINTS="0"; POLICY_MODE="strict"; SCANNER="warpscout"
  select_best_endpoint_warpscout >/dev/null 2>&1 || fail "WARPSCOUT integration"
  arg_value() { awk -v key="$1" '$0==key {getline; print; exit}' "$WARPWP_FAKE_ARGS"; }
  [[ "$(arg_value -n):$(arg_value -jt):$(arg_value -tun-ping-count):$(arg_value -node)" == "2:4:7:HEL,ARN" ]] || fail "WARPSCOUT arguments"
  [[ "$(cut -f1 <<< "$APPLIED_LINE")" == "162.159.192.9:2408" ]] || fail "WARPSCOUT selected endpoint"

  # wireproxy reads only the first Address line, so new configs put both addresses on one.
  wg() { cat > /dev/null; printf '%s\n' 'public-key'; }
  # $1: IPv4, $2: IPv6, $3: peer key, $4: endpoint; as JSON strings, so \n is a line break.
  account() {
    printf '{"id":"device-id","token":"device-token","config":{"interface":{"addresses":{"v4":"%s","v6":"%s"}},"peers":[{"public_key":"%s","endpoint":{"host":"%s"}}]}}\n' "$@" > "$ACCOUNT_JSON"
  }
  v4=172.16.0.2; v6=2606:4700:110:8a00::1; host=engage.cloudflareclient.com:2408
  key='bmXOC+F1QSPGQ2ObwTOu6NWKSLW89kykyGw4RrHkGOU='
  account "$v4" "$v6" "$key" "$host"
  WARP_CONF="$tmp_dir/written-warp.conf"; PROXY_CONF="$tmp_dir/written-proxy.conf"; LEGACY_WARP_CONF="$tmp_dir/written-legacy.conf"
  write_configs >/dev/null || fail "write_configs"
  for written in "$PROXY_CONF" "$WARP_CONF"; do
    [[ "$(grep '^Address' "$written")" == 'Address = 172.16.0.2/32, 2606:4700:110:8a00::1/128' ]] || fail "one Address line in $(basename "$written")"
  done

  # Account fields go into the configs as they are, so anything but the expected format is refused.
  account "$v4" "$v6" "$key" '[2606:4700:d0::a29f:c001]:2408'
  expect_true "an IPv6 endpoint is valid" validate_account_pair "$ACCOUNT_JSON" "$PRIVATE_KEY_FILE"
  refused() {
    local label="$1"; shift
    account "$@"
    expect_false "$label must be refused" validate_account_pair "$ACCOUNT_JSON" "$PRIVATE_KEY_FILE"
  }
  refused "an IPv4 address with a mask" "$v4/32" "$v6" "$key" "$host"
  refused "an IPv6 address with a mask" "$v4" "$v6/128" "$key" "$host"
  refused "a line break behind an IPv6 zone" "$v4" 'fe80::1%x\nADDRESS_V6=y' "$key" "$host"
  refused "a short key" "$v4" "$v6" "${key:1}" "$host"
  refused "a key with a line break" "$v4" "$v6" "$key\\n" "$host"
  refused "port 0" "$v4" "$v6" "$key" engage.cloudflareclient.com:0
  refused "a port above 65535" "$v4" "$v6" "$key" engage.cloudflareclient.com:65536
  refused "an endpoint without a port" "$v4" "$v6" "$key" engage.cloudflareclient.com
  refused "a broken IPv6 endpoint" "$v4" "$v6" "$key" '[1:]:2408'
  refused "config lines in the endpoint" "$v4" "$v6" "$key" "$host"'\nENDPOINT=\nENDPOINT=[Socks5]\nENDPOINT=BindAddress = 0.0.0.0:1080'
  rm -f "$WARP_CONF" "$PROXY_CONF" "$LEGACY_WARP_CONF"
  if write_configs >/dev/null 2>&1; then fail "write_configs must refuse an account with config lines in it"; fi
  for written in "$WARP_CONF" "$PROXY_CONF" "$LEGACY_WARP_CONF"; do
    [[ ! -e "$written" ]] || fail "a refused account must write nothing to $(basename "$written")"
  done
  unset -f wg
fi

expect_true "valid IPv4 endpoint" valid_scanned_endpoint 162.159.192.1:2408
expect_true "valid IPv6 endpoint" valid_scanned_endpoint '[2606:4700:103::1]:443'
expect_false "invalid scanned endpoint" valid_scanned_endpoint 'bad;endpoint:2408'
expect_false "invalid IPv4 endpoint" valid_scanned_endpoint '999.159.192.1:2408'
expect_false "invalid IPv6 endpoint" valid_scanned_endpoint '[1:]:443'
SOCKS_HOST="0.0.0.0"; SOCKS_PORT="40123"
[[ "$(socks_proxy_url)" == "socks5h://127.0.0.1:40123" ]] || fail "wildcard IPv4 bind must use loopback for checks"
SOCKS_HOST="[::1]"
[[ "$(socks_proxy_url)" == "socks5h://[::1]:40123" ]] || fail "IPv6 proxy URL must be bracketed"

# A failed registration backup must never remove the current account/key pair.
REG_DIR="$tmp_dir/registration"
mkdir -p "$REG_DIR"
WG_DIR="$REG_DIR"
ACCOUNT_JSON="$REG_DIR/warp-account.json"
PRIVATE_KEY_FILE="$REG_DIR/warp-private.key"
TMP_DIR="$tmp_dir"
printf '%s\n' 'old-private-key' > "$PRIVATE_KEY_FILE"
printf '%s\n' '{"old":"account"}' > "$ACCOUNT_JSON"
command cp "$PRIVATE_KEY_FILE" "$tmp_dir/original-private.key"
command cp "$ACCOUNT_JSON" "$tmp_dir/original-account.json"
FORCE_REGISTER="1"
wg() { case "$1" in genkey) printf '%s\n' 'new-private-key' ;; pubkey) printf '%s\n' 'new-public-key' ;; esac; }
curl() { printf '%s\n' '{"new":"account"}'; }
validate_account_pair() { return 0; }
cp() { return 1; }
if register_warp_account >/dev/null 2>&1; then fail "registration must stop when backup fails"; fi
cmp -s "$PRIVATE_KEY_FILE" "$tmp_dir/original-private.key" || fail "failed backup must preserve private key"
cmp -s "$ACCOUNT_JSON" "$tmp_dir/original-account.json" || fail "failed backup must preserve account"

# The full install transaction restores every managed file before returning an
# error to the caller. The test avoids systemd and the real /root backup path.
unset -f cp wg curl validate_account_pair
INSTALL_BACKUP_ROOT="$tmp_dir/install-backups"
WARP_CONF="$REG_DIR/warp.wireproxy.conf"
LEGACY_WARP_CONF="$REG_DIR/warp.conf"
PROXY_CONF="$REG_DIR/proxy.conf"
GOOD_ENDPOINTS_FILE="$REG_DIR/good"
BAD_ENDPOINTS_FILE="$REG_DIR/bad"
SERVICE_FILE="$REG_DIR/wireproxy.service"
for managed in "$WARP_CONF" "$LEGACY_WARP_CONF" "$PROXY_CONF" "$ACCOUNT_JSON" "$PRIVATE_KEY_FILE" "$GOOD_ENDPOINTS_FILE" "$BAD_ENDPOINTS_FILE" "$SERVICE_FILE"; do
  printf 'original:%s\n' "$(basename "$managed")" > "$managed"
  command cp "$managed" "$managed.before"
done
systemctl() { return 0; }
begin_install_transaction || fail "begin install transaction"
for managed in "$WARP_CONF" "$LEGACY_WARP_CONF" "$PROXY_CONF" "$ACCOUNT_JSON" "$PRIVATE_KEY_FILE" "$GOOD_ENDPOINTS_FILE" "$BAD_ENDPOINTS_FILE" "$SERVICE_FILE"; do printf 'changed\n' > "$managed"; done
rollback_install_transaction || fail "rollback install transaction"
for managed in "$WARP_CONF" "$LEGACY_WARP_CONF" "$PROXY_CONF" "$ACCOUNT_JSON" "$PRIVATE_KEY_FILE" "$GOOD_ENDPOINTS_FILE" "$BAD_ENDPOINTS_FILE" "$SERVICE_FILE"; do cmp -s "$managed" "$managed.before" || fail "rollback must restore $(basename "$managed")"; done

# Where systemd can hand the config over, wireproxy runs without root; elsewhere the old unit stays as it was.
SYSTEMD_VERSION_LINE=""
systemctl() { [[ "$*" != "--version" ]] || printf '%s\n' "$SYSTEMD_VERSION_LINE" '+PAM +AUDIT +SELINUX'; }
for SYSTEMD_VERSION_LINE in 'systemd 247 (247.3-7+deb11u4)' 'systemd 255 (255.4-1ubuntu8.12)'; do
  expect_true "sandbox on $SYSTEMD_VERSION_LINE" service_sandbox_supported
done
for SYSTEMD_VERSION_LINE in 'systemd 246 (246.1)' '' 'garbage' 'systemd v255' 'systemd 255x'; do
  expect_false "no sandbox on '$SYSTEMD_VERSION_LINE'" service_sandbox_supported
done
systemctl() { :; }
expect_false "no sandbox when systemctl prints nothing" service_sandbox_supported
systemctl() { return 127; }
expect_false "no sandbox when systemctl fails" service_sandbox_supported

unit="$tmp_dir/unit-text"
unit_has() { grep -qxF -- "$1" "$unit"; }
SOCKS_PORT="1024"
service_unit_text /opt/bin/wireproxy 1 > "$unit" || fail "sandboxed unit text"
for line in '[Unit]' '[Service]' '[Install]' 'DynamicUser=yes' "LoadCredential=conf:$PROXY_CONF" \
  'ExecStart=/opt/bin/wireproxy -c ${CREDENTIALS_DIRECTORY}/conf' 'PrivateUsers=true' 'CapabilityBoundingSet=' 'AmbientCapabilities='; do
  expect_true "the sandboxed unit has $line" unit_has "$line"
done
if grep -q '^User=' "$unit"; then fail "the sandboxed unit must not name a user"; fi
SOCKS_PORT="1023"
service_unit_text /opt/bin/wireproxy 1 > "$unit" || fail "sandboxed unit text for a low port"
expect_true "a low port needs its capability in the bounding set" unit_has 'CapabilityBoundingSet=CAP_NET_BIND_SERVICE'
expect_true "a low port needs its ambient capability" unit_has 'AmbientCapabilities=CAP_NET_BIND_SERVICE'
if grep -q 'PrivateUsers' "$unit"; then fail "a low port cannot be bound in a private user namespace"; fi
SOCKS_PORT="40000"

plain_unit="$tmp_dir/unit-plain"
cat > "$plain_unit" <<EOF_PLAIN
[Unit]
Description=WireProxy for WARP
Documentation=https://github.com/windtf/wireproxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/opt/bin/wireproxy -c $PROXY_CONF
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF_PLAIN
service_unit_text /opt/bin/wireproxy 0 > "$unit" || fail "plain unit text"
cmp -s "$unit" "$plain_unit" || fail "the unit for an old systemd must not change"

find_wireproxy_bin() { printf '%s' /opt/bin/wireproxy; }
systemctl() { [[ "$*" != "--version" ]] || printf '%s\n' "$SYSTEMD_VERSION_LINE"; }
SYSTEMD_VERSION_LINE='systemd 255 (255.4-1ubuntu8.12)'
create_service 2>/dev/null || fail "create a sandboxed service"
service_unit_text /opt/bin/wireproxy 1 > "$unit"
cmp -s "$SERVICE_FILE" "$unit" || fail "a new systemd gets the sandboxed unit"
[[ "$SERVICE_SANDBOXED" == "1" ]] || fail "the sandboxed unit must be remembered"
expect_true "a sandboxed unit can be replaced" fall_back_to_plain_service 2>/dev/null
cmp -s "$SERVICE_FILE" "$plain_unit" || fail "the fall-back writes the old unit"
[[ "$SERVICE_SANDBOXED" == "0" ]] || fail "the fall-back must be remembered"
printf 'own unit\n' > "$SERVICE_FILE"
expect_false "nothing to fall back from" fall_back_to_plain_service
[[ "$(cat "$SERVICE_FILE")" == "own unit" ]] || fail "a unit this run did not write must be left alone"
SERVICE_SANDBOXED="1"
create_service plain 2>/dev/null || fail "create a plain service"
cmp -s "$SERVICE_FILE" "$plain_unit" || fail "a plain service can be asked for on any systemd"
[[ "$SERVICE_SANDBOXED" == "0" ]] || fail "a plain service is not sandboxed"
SYSTEMD_VERSION_LINE='systemd 246 (246.1)'; SERVICE_SANDBOXED="1"; : > "$SERVICE_FILE"
create_service 2>/dev/null || fail "create a service on an old systemd"
cmp -s "$SERVICE_FILE" "$plain_unit" || fail "an old systemd gets the old unit"
[[ "$SERVICE_SANDBOXED" == "0" ]] || fail "an old systemd has no sandbox"

# The network and systemd a whole run meets, for the script sourced into the same shell.
fake_host() {
  WG_DIR="$e2e/wg"; PROXY_CONF="$WG_DIR/proxy.conf"; WARP_CONF="$WG_DIR/warp.wireproxy.conf"
  LEGACY_WARP_CONF="$WG_DIR/warp.conf"; ACCOUNT_JSON="$WG_DIR/account"; PRIVATE_KEY_FILE="$WG_DIR/key"
  GOOD_ENDPOINTS_FILE="$WG_DIR/good"; BAD_ENDPOINTS_FILE="$WG_DIR/bad"; SERVICE_FILE="$WG_DIR/unit"
  INSTALL_BACKUP_ROOT="$e2e/backup"; QUICK_CHECK_RETRY_DELAY=0; STABILITY_PROBES=3
  CRON_FILE="$WG_DIR/cron"; TIMER_SERVICE_FILE="$WG_DIR/timer-unit"
  INTERNAL_LOCK_FILE="$e2e/locks/native.lock"
  # The run keeps its temporary directory, and looks for leftovers of killed runs, under the test's own.
  RUN_DIR_PREFIX="$e2e/run/warp-wireproxy-native"; mkdir -p "$e2e/run"
  require_root() { :; }
  check_deps_light() { :; }
  if [[ "$OSTYPE" != linux* ]]; then acquire_internal_lock() { :; }; fi  # no flock in Git Bash
  find_wireproxy_bin() { printf '%s' true; }
  PORT_WAIT_TRIES=3
  # UNIT_FAILS: the units with which wireproxy never opens its port, "sandboxed" or "any".
  socks_port_listening() {
    case "${UNIT_FAILS:-}" in
      sandboxed) ! grep -qx 'DynamicUser=yes' "$SERVICE_FILE" ;;
      any) return 1 ;;
    esac
  }
  ss() { :; }
  ip() { return 1; }
  systemctl() {
    local state="$SERVICE_STATE"
    [[ -e "$e2e/stopped" ]] && state=disabled
    printf '%s\n' "$*" >> "$e2e/systemctl.log"
    case "$*" in
      *wg-quick@*|*warp-svc*) return 1 ;;
      'is-active --quiet wireproxy') [[ "$state" == "enabled" ]] ;;
      # Without SYSTEMD_VERSION the version is unknown, and a run writes the unit without a sandbox.
      --version) [[ -z "${SYSTEMD_VERSION:-}" ]] || printf 'systemd %s (test)\n' "$SYSTEMD_VERSION" ;;
      'is-enabled wireproxy') printf '%s\n' "$state"; [[ "$state" == "enabled" ]] ;;
      *) return 0 ;;
    esac
  }
  curl() {
    local conf="$PROXY_CONF" url="" arg
    for arg in "$@"; do
      [[ "$arg" == "socks5h://127.0.0.1:$SCAN_SOCKS_PORT" ]] && conf="$SCAN_PROXY_CONF"
      if [[ "$arg" == https://* ]]; then url="$arg"; fi
    done
    # Like wireproxy: with both addresses, names go over IPv6 unless the config keeps them on IPv4.
    # "literal": the IPv6 test address answers while sites over IPv6 do not.
    if [[ "${IPV6_ANSWERS:-yes}" != "yes" ]]; then
      if [[ "$url" == "$TEST6_URL" && "$IPV6_ANSWERS" == "no" ]]; then return 28; fi
      if [[ "$url" == "$TEST_URL" ]] && grep -q '^Address = .*:' "$conf" && ! grep -qx 'ResolveStrategy = ipv4' "$conf"; then return 28; fi
    fi
    if [[ "${IPV4_ANSWERS:-yes}" == "no" && "$url" == "$TEST4_URL" ]]; then return 28; fi
    if [[ "$STOP_AT" == "scan" && "$conf" == "$SCAN_PROXY_CONF" ]]; then : > "$e2e/stopped"; fi
    # A working live tunnel that loses every LOSE_EVERY-th request.
    if [[ "$conf" == "$PROXY_CONF" && -n "${LOSE_EVERY:-}" ]]; then
      local sent
      sent=$(($(cat "$e2e/sent" 2>/dev/null || echo 0) + 1))
      echo "$sent" > "$e2e/sent"
      ((sent % LOSE_EVERY)) || return 28
      printf 'ip=1.1.1.1\ncolo=HEL\nloc=FI\nwarp=on\n__TIME_TOTAL__=0.100000\n__HTTP_CODE__=200\n'
      return 0
    fi
    # A live tunnel silent for its first LIVE_SILENT requests and answering after them, on any endpoint.
    if [[ "$conf" == "$PROXY_CONF" && -n "${LIVE_SILENT:-}" ]]; then
      local asked
      asked=$(($(cat "$e2e/asked" 2>/dev/null || echo 0) + 1))
      echo "$asked" > "$e2e/asked"
      ((asked > LIVE_SILENT)) || return 28
      printf 'ip=1.1.1.1\ncolo=HEL\nloc=FI\nwarp=on\n__TIME_TOTAL__=0.100000\n__HTTP_CODE__=200\n'
      return 0
    fi
    grep -q '188.114.96.10:2408' "$conf" || return 28
    # An interruption: after SILENT_AFTER requests the live proxy answers none of the next SILENT_LIVE.
    if [[ "$conf" == "$PROXY_CONF" && -n "${SILENT_LIVE:-}" ]]; then
      local seen
      seen=$(($(cat "$e2e/silent" 2>/dev/null || echo 0) + 1))
      echo "$seen" > "$e2e/silent"
      if ((seen > ${SILENT_AFTER:-0} && seen <= ${SILENT_AFTER:-0} + SILENT_LIVE)); then return 28; fi
    fi
    # The first request after the switch fails, like a handshake that is not up yet.
    if [[ "$conf" == "$PROXY_CONF" && ! -e "$e2e/handshake-up" ]]; then : > "$e2e/handshake-up"; return 28; fi
    # A Stop during the final check leaves nothing answering.
    if [[ "$STOP_AT" == "final" && "$conf" == "$PROXY_CONF" ]]; then : > "$e2e/stopped"; return 28; fi
    printf 'ip=1.1.1.1\ncolo=HEL\nloc=FI\nwarp=on\n__TIME_TOTAL__=0.100000\n__HTTP_CODE__=200\n'
  }
}
# The whole `--check` run, through its exit trap: a repaired endpoint has to survive the process,
# and a service switched off with `systemctl disable` has to stay off, also when that happens mid-run.
run_full_check() (
  # shellcheck source=../warp-wireproxy-native.sh
  source "$ROOT_DIR/warp-wireproxy-native.sh"
  fake_host
  main --check --endpoints '188.114.96.10:2408'
)
full_check() {
  SERVICE_STATE="$1"; STOP_AT="${2:-}"
  e2e="$tmp_dir/check-$SERVICE_STATE-$STOP_AT"
  mkdir -p "$e2e/wg"
  printf '%s\n' '[Peer]' 'Endpoint = 162.159.192.1:1111' '' '[Socks5]' 'BindAddress = 127.0.0.1:40000' > "$e2e/wg/proxy.conf"
  : > "$e2e/wg/unit"; : > "$e2e/systemctl.log"
  printf '%s\n' '*/10 * * * * root flock -n /var/lock/warpwp-check.lock /usr/local/bin/warp-wireproxy-native.sh --check --scan-count 25 --enough-good 1' > "$e2e/wg/cron"
  # Not in a condition: the script relies on its own set -e.
  set +e
  run_full_check > "$e2e/out.log" 2>&1
  check_rc=$?
  set -e
  [[ "$check_rc" == "${3:-0}" ]] || { cat "$e2e/out.log" >&2; fail "--check ($SERVICE_STATE $STOP_AT) exited with $check_rc"; }
}

full_check enabled
grep -q '^\*/2 ' "$e2e/wg/cron" || fail "--check must move the old ten minute schedule to two minutes"
grep -q ' flock -n -o /var/lib/warpwp/check.lock /usr' "$e2e/wg/cron" || fail "--check must move the old lock path"
grep -q '^Endpoint = 188.114.96.10:2408' "$e2e/wg/proxy.conf" || fail "--check must keep the repaired endpoint after it exits"
[[ -e "$e2e/handshake-up" ]] || fail "the transient final check failure was not exercised"
if grep -q 'system WARP' "$e2e/out.log"; then fail "a clean host must not be warned about system WARP"; fi

full_check disabled
grep -q '^Endpoint = 162.159.192.1:1111' "$e2e/wg/proxy.conf" || fail "--check must not touch a disabled service"
if grep -q '^restart wireproxy\|^start wireproxy' "$e2e/systemctl.log"; then fail "--check started a disabled service"; fi

full_check enabled scan
grep -q '^Endpoint = 162.159.192.1:1111' "$e2e/wg/proxy.conf" || fail "a Stop during the scan must leave the endpoint alone"
if grep -q '^restart wireproxy\|^start wireproxy' "$e2e/systemctl.log"; then fail "--check restarted a service stopped during the scan"; fi

full_check enabled final 1
grep -q '^Endpoint = 162.159.192.1:1111' "$e2e/wg/proxy.conf" || fail "a failed final check must restore the endpoint"
[[ "$(grep -c '^restart wireproxy' "$e2e/systemctl.log")" == "1" ]] || fail "the rollback restarted a service stopped during the final check"

# Whole runs on a working tunnel, where IPv6 or IPv4 inside it may or may not answer.
run_ok() {
  set +e
  "$1" > "$e2e/out.log" 2>&1
  check_rc=$?
  set -e
  [[ "$check_rc" == "0" ]] || { cat "$e2e/out.log" >&2; fail "$1 (IPv6 $IPV6_ANSWERS, IPv4 $IPV4_ANSWERS) exited with $check_rc"; }
}
new_host() {
  SERVICE_STATE=enabled; STOP_AT=""; IPV6_ANSWERS="$2"; IPV4_ANSWERS="yes"
  e2e="$tmp_dir/$1"
  mkdir -p "$e2e/wg"
  : > "$e2e/systemctl.log"
}
write_proxy_conf() {
  printf '%s\n' '[Interface]' "$@" '' '[Peer]' 'Endpoint = 188.114.96.10:2408' '' '[Socks5]' 'BindAddress = 127.0.0.1:40000' > "$e2e/wg/proxy.conf"
  : > "$e2e/wg/unit"
}
restarts() { grep -c '^restart wireproxy' "$e2e/systemctl.log" || true; }
pinned() { grep -qx 'ResolveStrategy = ipv4' "$e2e/wg/proxy.conf"; }
merged='Address = 172.16.0.2/32, 2606:4700:110:8a00::1/128'
# Versions before 1.2.9 wrote the addresses on two lines, of which wireproxy reads only the first.
old_lines=('Address = 172.16.0.2/32' 'Address = 2606:4700:110:8a00::1/128')

new_host old-config yes; write_proxy_conf "${old_lines[@]}"
run_ok run_full_check
grep -qx "$merged" "$e2e/wg/proxy.conf" || fail "--check must put both addresses on one line"
[[ "$(grep -c '^Address' "$e2e/wg/proxy.conf")" == "1" ]] || fail "--check must drop the second Address line"
expect_false "a working IPv6 must stay preferred" pinned
run_ok run_full_check
[[ "$(restarts)" == "1" ]] || fail "merging restarts wireproxy once, and a merged config is left alone"

new_host old-config-no-ipv6 no; write_proxy_conf "${old_lines[@]}"
run_ok run_full_check
expect_true "without IPv6 in the tunnel names stay on IPv4" pinned
run_ok run_full_check
[[ "$(restarts)" == "2" ]] || fail "a missing IPv6 must not restart wireproxy at every check"
if grep -q 'перескан' "$e2e/out.log"; then fail "names kept on IPv4 must not look like a dead tunnel"; fi
IPV6_ANSWERS=yes; run_ok run_full_check
expect_true "IPv6 is not tried again within an hour of a failed probe" pinned
touch -d '2 hours ago' "$e2e/wg/warp-ipv6.failed"
run_ok run_full_check
expect_false "IPv6 that answers again is used again" pinned
[[ "$(restarts)" == "3" ]] || fail "turning IPv6 back on takes one restart"
IPV6_ANSWERS=no; run_ok run_full_check
expect_true "IPv6 that stops answering later keeps names on IPv4" pinned
if grep -q 'перескан' "$e2e/out.log"; then fail "losing IPv6 must not start an endpoint scan"; fi
[[ "$(grep -c '^\[Resolve\]' "$e2e/wg/proxy.conf")" == "1" ]] || fail "one Resolve section at a time"
# A failed retry waits another hour: each probe of a dead IPv6 is long and holds the check lock.
restarts_before="$(restarts)"
touch -d '2 hours ago' "$e2e/wg/warp-ipv6.failed"
run_ok run_full_check
[[ -n "$(find "$e2e/wg/warp-ipv6.failed" -mmin -60)" ]] || fail "a failed IPv6 retry is not repeated for an hour"
[[ "$(restarts)" == "$restarts_before" ]] || fail "a failed IPv6 retry restarts nothing"
# An endpoint switch rewrites the config, which must not put the retry off. A config pinned by an
# older version has no mark and is retried at once.
IPV6_ANSWERS=yes
touch -d '2 hours ago' "$e2e/wg/warp-ipv6.failed"; touch "$e2e/wg/proxy.conf"
run_ok run_full_check
expect_false "a config changed just now does not delay the retry of an old failure" pinned
IPV6_ANSWERS=no; run_ok run_full_check
expect_true "IPv6 failing once more keeps names on IPv4" pinned
rm -f "$e2e/wg/warp-ipv6.failed"; IPV6_ANSWERS=yes; run_ok run_full_check
expect_false "a pin without a mark is retried at once" pinned

new_host own-resolve no; write_proxy_conf "$merged"
printf '%s\n' '[Resolve]' 'ResolveStrategy = ipv4' >> "$e2e/wg/proxy.conf"
cp "$e2e/wg/proxy.conf" "$e2e/own.conf"
run_ok run_full_check
cmp -s "$e2e/wg/proxy.conf" "$e2e/own.conf" || fail "a Resolve section of the user's is left alone"
[[ "$(restarts)" == "0" ]] || fail "nothing to restart for a user's own setting"

# The test address can answer while sites fail over IPv6: that must cost neither the endpoint nor an install.
new_host names-fail literal; write_proxy_conf "$merged"
run_ok run_full_check
expect_true "sites failing over IPv6 move names to IPv4" pinned
if grep -q 'перескан' "$e2e/out.log"; then fail "IPv6 alone must not start a scan"; fi
[[ "$(restarts)" == "1" ]] || fail "falling back takes one restart"
run_ok run_full_check
[[ "$(restarts)" == "1" ]] || fail "the next check must not go back to IPv6 yet"

# A scan judges by name, so 1.1.1.1 alone must not start one: it would restart the proxy at every check.
new_host no-ipv4 yes; write_proxy_conf "$merged"; IPV4_ANSWERS=no
run_ok run_full_check
grep -q 'IPv4 через WARP не отвечает' "$e2e/out.log" || fail "a silent IPv4 address must be reported"
if grep -q 'перескан' "$e2e/out.log"; then fail "1.1.1.1 alone must not start a scan"; fi
[[ "$(restarts)" == "0" ]] || fail "1.1.1.1 alone must not restart the proxy"

# With IPv6 missing too, the repair still has to leave names on IPv4: the scan has just shown IPv4 works.
new_host no-ipv4-no-ipv6 no; write_proxy_conf "$merged"; IPV4_ANSWERS=no
run_ok run_full_check
expect_true "a repair moves names to IPv4 even when 1.1.1.1 is silent" pinned
settled="$(restarts)"
run_ok run_full_check
[[ "$(restarts)" == "$settled" ]] || fail "the next check must leave the repaired proxy alone"

# A tunnel that goes silent for a moment and comes back is neither restarted nor moved to IPv4: not
# during the IPv6 probe, not before the fall-back to IPv4, and not when the race runs.
for blip in '2 6' '0 5' '0 9'; do
  new_host "blip-${blip/ /-}" yes; write_proxy_conf "$merged"
  SILENT_AFTER="${blip% *}"; SILENT_LIVE="${blip#* }"
  run_ok run_full_check
  SILENT_AFTER=""; SILENT_LIVE=""
  [[ "$(restarts)" == "0" ]] || fail "a tunnel back by itself must not be restarted (silent: $blip)"
  expect_false "a tunnel back by itself keeps IPv6 (silent: $blip)" pinned
done

# Down for the check but back before the race is over, with another endpoint winning it: the tunnel
# stays where it is. The next failure of that endpoint moves it.
recovered_check() (
  # shellcheck source=../warp-wireproxy-native.sh
  source "$ROOT_DIR/warp-wireproxy-native.sh"
  fake_host
  main --check --endpoints '162.159.192.1:1111,188.114.96.10:2408'
)
new_host recovered yes
printf '%s\n' '[Peer]' 'Endpoint = 162.159.192.1:1111' '' '[Socks5]' 'BindAddress = 127.0.0.1:40000' > "$e2e/wg/proxy.conf"
: > "$e2e/wg/unit"
# The quick check asks twice and the IPv4 probe three times before the race starts.
LIVE_SILENT=5
run_ok recovered_check
grep -q '^Endpoint = 162.159.192.1:1111' "$e2e/wg/proxy.conf" || fail "a tunnel back by itself keeps its endpoint"
[[ "$(restarts)" == "0" ]] || fail "a tunnel back by itself is not restarted"
grep -q 'Endpoint оставлен прежним: 162.159.192.1:1111' "$e2e/out.log" || fail "the report names the endpoint that stayed"
rm -f "$e2e/asked"
run_ok recovered_check
grep -q '^Endpoint = 188.114.96.10:2408' "$e2e/wg/proxy.conf" || fail "an endpoint that fails again soon is replaced"
[[ "$(restarts)" == "1" ]] || fail "replacing it takes one restart"
LIVE_SILENT=""

# A tunnel that works and loses requests: one in three restarts it on the second check, one in six never.
new_host lossy-little yes; write_proxy_conf
LOSE_EVERY=6
run_ok run_full_check
run_ok run_full_check
[[ "$(restarts)" == "0" ]] || fail "two lost probes leave the tunnel alone"
new_host lossy yes; write_proxy_conf
LOSE_EVERY=3
run_ok run_full_check
[[ "$(restarts)" == "0" ]] || fail "one lossy check does not restart"
run_ok run_full_check
[[ "$(restarts)" == "1" ]] || fail "a tunnel lossy twice in a row is restarted"
grep -q '^Endpoint = 188.114.96.10:2408' "$e2e/wg/proxy.conf" || fail "a restart for loss keeps the endpoint"
grep -q 'Перезапуск не помог' "$e2e/out.log" || fail "the log says the loss survived the restart"
touch -d '2 hours ago' "$e2e/wg/warp-loss.restarted"
run_ok run_full_check
run_ok run_full_check
[[ "$(restarts)" == "1" ]] || fail "a restart that did not help is not repeated within six hours"
LOSE_EVERY=""

run_full_install() (
  # shellcheck source=../warp-wireproxy-native.sh
  source "$ROOT_DIR/warp-wireproxy-native.sh"
  fake_host
  install_deps() { :; }
  ensure_wireproxy_installed() { :; }
  wg() { cat > /dev/null; printf '%s\n' 'public-key'; }
  register_warp_account() {
    printf '%s\n' 'private-key-value' > "$PRIVATE_KEY_FILE"
    printf '%s' '{"id":"device-id","token":"device-token","config":{"interface":{"addresses":{"v4":"172.16.0.2","v6":"2606:4700:110:8a00::1"}},"peers":[{"public_key":"bmXOC+F1QSPGQ2ObwTOu6NWKSLW89kykyGw4RrHkGOU=","endpoint":{"host":"188.114.96.10:2408"}}]}}' > "$ACCOUNT_JSON"
  }
  main --endpoints '188.114.96.10:2408'
)
if [[ "${WARPWP_SKIP_PYTHON_TEST:-0}" != "1" ]]; then
  new_host install-no-ipv6 no
  run_ok run_full_install
  expect_true "an install works where IPv6 does not answer" pinned
  run_ok run_full_install
  expect_true "a repeated install keeps names on IPv4" pinned
  new_host install-names-fail literal
  run_ok run_full_install
  expect_true "an install survives IPv6 that fails for sites" pinned
  new_host install yes
  run_ok run_full_install
  grep -qx "$merged" "$e2e/wg/proxy.conf" || fail "an install writes both addresses on one line"
  expect_false "an install prefers a working IPv6" pinned

  # A server whose kernel or security profile does not let the sandboxed unit start.
  sandboxed() { grep -qx 'DynamicUser=yes' "$e2e/wg/unit"; }
  run_fails() {
    set +e
    "$1" > "$e2e/out.log" 2>&1
    check_rc=$?
    set -e
    [[ "$check_rc" != "0" ]] || { cat "$e2e/out.log" >&2; fail "$1 must fail when wireproxy does not start"; }
  }
  new_host install-sandboxed yes; SYSTEMD_VERSION=255
  run_ok run_full_install
  expect_true "an install on a new systemd is sandboxed" sandboxed
  if grep -q 'в изолированном unit' "$e2e/out.log"; then fail "a sandboxed unit that starts needs no fall-back"; fi
  new_host install-sandbox-fails yes; UNIT_FAILS=sandboxed
  run_ok run_full_install
  expect_false "an install falls back to the old unit" sandboxed
  grep -q "^ExecStart=true -c $e2e/wg/proxy.conf$" "$e2e/wg/unit" || fail "the old unit reads the config itself"
  grep -q 'не запустился в изолированном unit' "$e2e/out.log" || fail "the log says the sandbox was given up"
  # --check writes the unit only when it is missing, and may replace only a unit it has written.
  rm -f "$e2e/wg/unit"
  run_ok run_full_check
  [[ -s "$e2e/wg/unit" ]] || fail "--check must write a missing unit"
  expect_false "--check falls back to the old unit too" sandboxed
  printf '%s\n' 'DynamicUser=yes' > "$e2e/wg/unit"
  run_fails run_full_check
  expect_true "a unit from an earlier run keeps its sandbox" sandboxed
  new_host install-nothing-starts yes; UNIT_FAILS=any
  run_fails run_full_install
  grep -q 'не запустился в изолированном unit' "$e2e/out.log" || fail "the old unit was not tried"
  [[ ! -e "$e2e/wg/unit" ]] || fail "a failed install must not leave its unit"
  SYSTEMD_VERSION=""; UNIT_FAILS=""
fi

printf '[OK] native policy/stability/cache tests completed\n'
