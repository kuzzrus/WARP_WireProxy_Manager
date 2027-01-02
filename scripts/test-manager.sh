#!/usr/bin/env bash
# Unit tests for manager helpers. They run without root, systemd, or network.
# shellcheck disable=SC2034

set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../warpwp.sh
source "$ROOT_DIR/warpwp.sh"

fail() { printf '[FAIL] %s\n' "$1" >&2; exit 1; }

tmp_dir="$(mktemp -d)"
trap 'rm -rf -- "$tmp_dir"' EXIT

CRON_FILE="$tmp_dir/warp-wireproxy-check"
TIMER_FILE="$tmp_dir/warp-wireproxy-check.timer"
TIMER_SERVICE_FILE="$tmp_dir/warp-wireproxy-check.service"
TIMER_ENV_FILE="$tmp_dir/warp-wireproxy-check.env"
printf '%s\n' \
  'SHELL=/bin/bash' \
  '*/7 * * * * root flock -n /var/lock/warpwp-check.lock /usr/local/bin/warp-wireproxy-native.sh --check' > "$CRON_FILE"

systemctl() {
  case "${1:-}:${2:-}:${3:-}" in
    cat:cron.service:*) return 0 ;;
    cat:crond.service:*) return 1 ;;
    is-active:--quiet:cron.service) return 0 ;;
    *) return 1 ;;
  esac
}

[[ "$(scheduler_name)" == "cron" ]] || fail "cron-only scheduler must be recognized"
schedule_output="$(scheduler_status)"
[[ "$schedule_output" == *'scheduler: cron'* && "$schedule_output" == *'cron schedule: */7 * * * *'* ]] || fail "scheduler status must succeed in cron-only mode"

WG_DIR="$tmp_dir/wireguard"
mkdir -p "$WG_DIR"
printf '%s\n' '[Socks5]' 'BindAddress = 127.0.0.1:40123' > "$WG_DIR/proxy.conf"
[[ "$(current_socks_host):$(current_socks_port)" == "127.0.0.1:40123" ]] || fail "custom BindAddress must be read from proxy.conf"

# A cron entry is lock-protected both in the form older versions wrote and in the current one.
[[ "$(cron_flock_bool)" == "1" ]] || fail "a cron entry with the old lock path must count as locked"
status_cron_file="$CRON_FILE"
CRON_FILE="$tmp_dir/cron-flock-forms"
printf '%s\n' '*/2 * * * * root flock -n -o /var/lib/warpwp/check.lock /usr/local/bin/warp-wireproxy-native.sh --check' > "$CRON_FILE"
[[ "$(cron_flock_bool)" == "1" ]] || fail "a cron entry with flock -n -o must count as locked"
printf '%s\n' '*/2 * * * * root /usr/local/bin/warp-wireproxy-native.sh --check' > "$CRON_FILE"
[[ "$(cron_flock_bool)" == "0" ]] || fail "a cron entry without flock must not count as locked"
CRON_FILE="$status_cron_file"

# Locks live in a directory of their own: a new one is private, an existing one keeps its mode
# (the path may point into a shared directory), and a symlink in its place is refused.
ensure_lock_dir "$tmp_dir/locks/new" || fail "a missing lock directory must be created"
[[ -d "$tmp_dir/locks/new" ]] || fail "lock directory was not created"
if [[ "$OSTYPE" == linux* ]]; then
  [[ "$(stat -c %a "$tmp_dir/locks/new")" == "700" ]] || fail "a new lock directory must be private"
  mkdir -m 0755 "$tmp_dir/locks/shared"
  ensure_lock_dir "$tmp_dir/locks/shared" || fail "an existing lock directory of the same user must be accepted"
  [[ "$(stat -c %a "$tmp_dir/locks/shared")" == "755" ]] || fail "an existing lock directory must keep its mode"
  ln -s "$tmp_dir/locks/shared" "$tmp_dir/locks/link"
  if ensure_lock_dir "$tmp_dir/locks/link" 2>/dev/null; then fail "a symlinked lock directory must be refused"; fi
fi

curl() { printf '%s\n' 'ip=198.51.100.10' 'colo=HEL' 'loc=FI' 'warp=on'; }
routing_danger_bool() { return 1; }
status_json_file="$tmp_dir/status.json"
status_json > "$status_json_file"
json_parser="${WARPWP_TEST_PYTHON_BIN:-python3}"
"$json_parser" -c 'import json, sys; data=json.load(open(sys.argv[1], encoding="utf-8")); assert data["socks5"]["port"] == 40123; assert data["cron"]["schedule"] == "*/7 * * * *"' "$status_json_file" || fail "status JSON must be valid and use live config"

bad_mtu="$tmp_dir/bad-mtu.conf"
printf '%s\n' '[Interface]' 'PrivateKey = private' 'Address = 10.0.0.2/32' 'MTU = nope' '[Peer]' 'PublicKey = public' 'Endpoint = 162.159.192.1:2408' > "$bad_mtu"
if wg_emit_json "$bad_mtu" >/dev/null 2>&1; then fail "non-numeric MTU must be rejected"; fi

two_peers="$tmp_dir/two-peers.conf"
printf '%s\n' '[Interface]' 'PrivateKey = private' 'Address = 10.0.0.2/32' '[Peer]' 'PublicKey = public-one' 'Endpoint = 162.159.192.1:2408' '[Peer]' 'PublicKey = public-two' 'Endpoint = 162.159.192.2:2408' > "$two_peers"
if wg_emit_json "$two_peers" >/dev/null 2>&1; then fail "multiple peers must be rejected"; fi

[[ "$(ask_timer_minutes 08)" == "8" ]] || fail "timer interval with a leading zero must normalize"

NATIVE_BIN="/bin/false"
LOCK_FILE="$tmp_dir/scan.lock"
acquire_admin_lock() { :; }
ensure_flock() { :; }

# Every scan and install calls --quiet: silent on a clean host, loud when there is something to clean.
routing_output="$(fix_routing --quiet 2>&1)"
[[ -z "$routing_output" ]] || fail "quiet routing guard must be silent without a system WARP"
routing_danger_bool() { return 0; }
routing_output="$(fix_routing --quiet 2>&1)"
[[ "$routing_output" == *'--fix-routing --force'* ]] || fail "system WARP must still be reported"
routing_danger_bool() { return 1; }

real_fix_routing="$(declare -f fix_routing)"
fix_routing() { :; }
flock() { return 0; }
if run_scan 1 test >/dev/null 2>&1; then fail "native scan failure must reach manager caller"; fi

flock() { [[ "${1:-}" == "-n" || "${1:-}" == "-w" ]] && return 75; return 0; }
if run_scan 1 test >/dev/null 2>&1; then fail "busy scan lock must fail"; else rc=$?; fi
[[ "$rc" == "75" ]] || fail "busy scan lock must return code 75"

# A scheduled check that ends while a manual one waits is not an error.
flock() { [[ "${1:-}" == "-n" ]] && return 75; return 0; }
NATIVE_BIN="/bin/true"
run_scan 1 test >/dev/null 2>&1 || fail "a scan must wait for the running check"
NATIVE_BIN="/bin/false"

# Removal must stop before any destructive action when either maintenance lock
# is busy; `if ! flock; rc=$?` used to turn the 75 into a false success.
NATIVE_LOCK_FILE="$tmp_dir/native.lock"
ensure_flock() { :; }
flock() { [[ "${1:-}" == "-w" ]] && return 75; return 0; }
for lock in acquire_check_lock acquire_native_lock; do
  if "$lock" >/dev/null 2>&1; then fail "busy maintenance lock must fail ($lock)"; else rc=$?; fi
  [[ "$rc" == "75" ]] || fail "busy maintenance lock must return code 75 ($lock)"
done

# A removal refused because a check is running leaves its scheduler in place.
(
  need_root() { :; }
  removed=""
  remove_timer_check_quiet() { removed+=timer; }
  remove_cron_check() { removed+=cron; }
  systemctl() { :; }
  if remove_safe <<<'y' >/dev/null 2>&1; then fail "removal must not go past a running check"; fi
  [[ -z "$removed" ]] || fail "a refused removal must not touch the scheduler"
)

# Even explicitly cleaning legacy system WARP must never flush numeric table
# 51820: wg-quick may have assigned it to an unrelated wg0 tunnel.
acquire_admin_lock() { :; }
TABLE_51820_FLUSHED=0
systemctl() { return 1; }
ip() {
  if [[ "$*" == *'route flush table 51820'* ]]; then TABLE_51820_FLUSHED=1; fi
  if [[ "${2:-}" == "link" ]]; then return 1; fi
  return 0
}
eval "$real_fix_routing"
fix_routing --force >/dev/null 2>&1 || fail "explicit routing cleanup mock"
[[ "$TABLE_51820_FLUSHED" == "0" ]] || fail "routing cleanup must not flush foreign table 51820"

xray_blocks="$(print_xray)"
[[ "$xray_blocks" == *'"settings": {"address": "127.0.0.1", "port": 40123}'* && "$xray_blocks" == *'"dialerProxy": "WARP-socks5"'* ]] || fail "printed outbounds must use the current Xray format"

# A failed menu action must not end the manager, and set -e must still hold inside it.
failing_action() { false; printf 'reached\n'; }
menu_output="$({ menu_action failing_action; printf 'menu alive\n'; } 2>&1)"
[[ "$menu_output" == *'menu alive'* && "$menu_output" != *'reached'* ]] || fail "menu action error handling"

# A new scheduler entry takes the check lock from the project's own directory and does not pass
# it on to the check (-o): a process that outlives the check must not keep the lock.
(
  CRON_FILE="$tmp_dir/new-cron"
  LOCK_FILE="$tmp_dir/scheduler-locks/check.lock"
  NATIVE_BIN="/bin/true"
  ensure_cron_daemon() { :; }
  cron_daemon_name() { echo cron; }
  systemctl() { :; }
  install_logrotate() { :; }
  flock() { :; }
  install_cron_check >/dev/null 2>&1 || fail "cron install mock"
  grep -Fq " root flock -n -o $LOCK_FILE /bin/true --check --scan-count " "$CRON_FILE" || fail "a new cron entry must use flock -n -o with the project lock directory"
  [[ -d "$tmp_dir/scheduler-locks" ]] || fail "scheduler install must create the lock directory"
  install_timer_check 5 >/dev/null 2>&1 || fail "timer install mock"
  grep -Fq "/usr/bin/flock -n -o $LOCK_FILE /bin/true --check --scan-count " "$TIMER_SERVICE_FILE" || fail "a new timer unit must use flock -n -o with the project lock directory"
)

# Removal deletes the lock files, the ones older versions kept in /var/lock, and the directory.
(
  LOCK_DIR="$tmp_dir/owned-locks"
  LOCK_FILE="$LOCK_DIR/check.lock"; NATIVE_LOCK_FILE="$LOCK_DIR/native.lock"; ADMIN_LOCK_FILE="$LOCK_DIR/admin.lock"
  LEGACY_LOCK_FILES=("$tmp_dir/legacy-check.lock")
  mkdir -p "$LOCK_DIR"
  : > "$LOCK_FILE"; : > "$NATIVE_LOCK_FILE"; : > "$ADMIN_LOCK_FILE"; : > "${LEGACY_LOCK_FILES[0]}"
  remove_lock_files
  [[ ! -e "$LOCK_DIR" && ! -e "${LEGACY_LOCK_FILES[0]}" ]] || fail "removal must delete the lock files and their directory"
)

timer_installed_bool() { echo 1; }
cron_installed_bool() { echo 0; }
get_timer_minutes() { echo 15; }
install_timer_check() { printf 'timer:%s' "$1"; }
install_cron_check() { printf 'cron'; }
[[ "$(install_scheduler_keeping_choice)" == "timer:15" ]] || fail "reinstall must keep the systemd timer"
timer_installed_bool() { echo 0; }
[[ "$(install_scheduler_keeping_choice)" == "cron" ]] || fail "without a timer the install uses cron"

printf '[OK] manager scheduler/config/lock tests completed\n'
