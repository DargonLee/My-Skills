#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/start-wda.sh"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  if [[ -n "${CASE_DIR:-}" && -f "$CASE_DIR/stderr" ]]; then
    printf '%s\n' '--- script stderr ---' >&2
    while IFS= read -r line; do
      printf '%s\n' "$line" >&2
    done <"$CASE_DIR/stderr"
  fi
  if [[ -n "${EVENTS:-}" && -f "$EVENTS" ]]; then
    printf '%s\n' '--- events ---' >&2
    while IFS= read -r line; do
      printf '%s\n' "$line" >&2
    done <"$EVENTS"
  fi
  exit 1
}

[[ -x "$SCRIPT" ]] || fail "start-wda.sh is missing or not executable"

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/midscene-ios-tests.XXXXXX")"
MOCK_BIN="$TEST_ROOT/bin"
SCRIPT_PID=""
mkdir -p "$MOCK_BIN"

cleanup() {
  pkill -KILL -f "$MOCK_BIN/ios" 2>/dev/null || true
  pkill -KILL -f "$MOCK_BIN/lsof" 2>/dev/null || true
  pkill -KILL -f "$MOCK_BIN/ps" 2>/dev/null || true
  pkill -KILL -f "$MOCK_BIN/sudo" 2>/dev/null || true
  if [[ -n "$SCRIPT_PID" ]] && kill -0 "$SCRIPT_PID" 2>/dev/null; then
    kill -KILL "$SCRIPT_PID" 2>/dev/null || true
    wait "$SCRIPT_PID" 2>/dev/null || true
  fi
  rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

record() {
  local event="$1"
  shift
  printf '%s' "$event" >>"$IOS_EVENTS"
  if (( $# > 0 )); then
    printf ' %s' "$@" >>"$IOS_EVENTS"
  fi
  printf '\n' >>"$IOS_EVENTS"
}

cat >"$MOCK_BIN/ios" <<'MOCK'
#!/usr/bin/env bash
set -eu

record() {
  local event="$1"
  shift
  printf '%s' "$event" >>"$IOS_EVENTS"
  if (( $# > 0 )); then
    printf ' %s' "$@" >>"$IOS_EVENTS"
  fi
  printf '\n' >>"$IOS_EVENTS"
}

case "${1:-}" in
  tunnel)
    case "${2:-}" in
      start)
        shift 2
        if [[ "${MOCK_REQUIRE_UDID:-0}" -eq 1 && " $* " != *" --udid=TEST-UDID "* ]]; then
          exit 2
        fi
        if [[ "${MOCK_TUNNEL_EXIT:-0}" -ne 0 ]]; then
          record tunnel-start "$@"
          exit "$MOCK_TUNNEL_EXIT"
        fi
        if [[ "${MOCK_IGNORE_TUNNEL_TERM:-0}" -eq 1 ]]; then
          trap '' INT TERM
        else
          trap 'record tunnel-stop; exit 0' INT TERM
        fi
        record tunnel-start "$@"
        if [[ "${MOCK_TUNNEL_EXIT_AFTER_READY:-0}" -eq 1 ]]; then
          while :; do
            if grep -q '^port-owned' "$IOS_EVENTS"; then
              record tunnel-exit
              exit 0
            fi
            sleep 0.05
          done
        fi
        while :; do sleep 0.05; done
        ;;
      ls)
        shift 2
        if [[ "${MOCK_TUNNEL_LS_HANG:-0}" -eq 1 ]]; then
          record tunnel-ls "$@"
          trap 'record tunnel-ls-stop; exit 0' INT TERM
          while :; do sleep 0.05; done
        fi
        if [[ "${MOCK_TUNNEL_EXIT:-0}" -ne 0 ]]; then
          exit 1
        fi
        for ((i = 0; i < 100; i++)); do
          if grep -q '^tunnel-start' "$IOS_EVENTS"; then
            break
          fi
          sleep 0.01
        done
        grep -q '^tunnel-start' "$IOS_EVENTS" || exit 1
        record tunnel-ls "$@"
        exit 0
        ;;
      *) exit 2 ;;
    esac
    ;;
  forward)
    forward_args=("$@")
    [[ "$1" == "forward" ]] || exit 2
    shift
    if [[ "${1:-}" == --udid=* ]]; then
      shift
    fi
    [[ "$#" -eq 2 && "$1" == "8100" && "$2" == "8100" ]] || exit 2
    printf '%s\n' "$$" >"$IOS_FORWARD_PID_FILE"
    if [[ "${MOCK_FORWARD_EXIT:-0}" -ne 0 ]]; then
      record forward-start "${forward_args[@]}"
      exit "$MOCK_FORWARD_EXIT"
    fi
    if [[ "${MOCK_IGNORE_FORWARD_TERM:-0}" -eq 1 ]]; then
      trap 'record forward-ignore-term' INT TERM
    else
      trap 'record forward-stop; exit 0' INT TERM
    fi
    record forward-start "${forward_args[@]}"
    if [[ "${MOCK_FORWARD_EXIT_AFTER_READY:-0}" -eq 1 ]]; then
      while :; do
        if grep -q '^port-owned' "$IOS_EVENTS"; then
          record forward-exit
          exit 9
        fi
        sleep 0.05
      done
    fi
    while :; do sleep 0.05; done
    ;;
  runwda)
    record wda-run "$@"
    [[ "$1" == "runwda" && "$2" == "--log-output=-" ]] || exit 2
    printf '%s\n' "$$" >"$IOS_WDA_PID_FILE"
    if [[ "${MOCK_WDA_HOLD:-0}" -eq 1 ]]; then
      if [[ "${MOCK_IGNORE_WDA_TERM:-0}" -eq 1 ]]; then
        trap 'record wda-ignore-term' INT TERM
      else
        trap 'record wda-stop; exit 0' INT TERM
      fi
      while :; do sleep 0.05; done
    fi
    exit "${MOCK_WDA_EXIT:-0}"
    ;;
  *) exit 2 ;;
esac
MOCK

cat >"$MOCK_BIN/sudo" <<'MOCK'
#!/usr/bin/env bash
set -eu

record() {
  printf '%s\n' "$1" >>"$IOS_EVENTS"
}

noninteractive=0
if [[ "${1:-}" == "-n" ]]; then
  noninteractive=1
  shift
fi
if [[ "${1:-}" == "kill" ]]; then
  if [[ "${MOCK_REQUIRE_SUDO_N:-0}" -eq 1 && "$noninteractive" -ne 1 ]]; then
    exit 2
  fi
  signal="TERM"
  if [[ "${2:-}" == "-KILL" ]]; then
    signal="KILL"
    [[ "$#" -eq 3 && "$3" =~ ^[0-9]+$ ]] || exit 2
    pid="$3"
  else
    [[ "$#" -eq 2 && "$2" =~ ^[0-9]+$ ]] || exit 2
    pid="$2"
  fi
  if [[ "$signal" == "KILL" ]]; then
    record tunnel-kill
  else
    record tunnel-term
  fi
  if [[ "${MOCK_SUDO_KILL_EXIT:-0}" -ne 0 ]]; then
    exit "$MOCK_SUDO_KILL_EXIT"
  fi
  if ! kill -s "$signal" "$pid"; then
    record tunnel-signal-failed
    exit 1
  fi
  exit 0
fi

if [[ "$*" == *" tunnel start"* ]]; then
  record sudo-tunnel-start
fi
unset GO_IOS_UDID
child=""
trap 'if [[ -n "$child" ]] && kill -0 "$child" 2>/dev/null; then kill -TERM "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; fi; record sudo-tunnel-stop; exit 0' INT TERM
"$@" &
child=$!
status=0
wait "$child" || status=$?
record sudo-tunnel-stop
exit "$status"
MOCK

cat >"$MOCK_BIN/ps" <<'MOCK'
#!/usr/bin/env bash
set -eu

if [[ "${MOCK_DELAY_SUDO_PS:-0}" -eq 1 && " $* " == *" -o command= "* ]]; then
  previous=""
  for argument in "$@"; do
    if [[ "$previous" == "-p" ]]; then
      actual="$(/bin/ps -ww -p "$argument" -o command= 2>/dev/null || true)"
      if [[ "$actual" == *"/bin/sudo "* ]]; then
        sleep 1
      fi
      break
    fi
    previous="$argument"
  done
fi

if [[ "${MOCK_STALE_FORWARD_IDENTITY:-0}" -eq 1 && -s "$IOS_FORWARD_PID_FILE" ]] \
  && grep -q '^wda-run' "$IOS_EVENTS"; then
  pid="$(cat "$IOS_FORWARD_PID_FILE")"
  if [[ " $* " == *" -p $pid "* ]]; then
    case " $* " in
      *" -o command= "*) printf 'unrelated process\n'; exit 0 ;;
      *" -o lstart= "*) printf 'Wed Nov 27 00:00:00 2020\n'; exit 0 ;;
      *" -o ppid= "*) printf '1\n'; exit 0 ;;
    esac
  fi
fi
exec /bin/ps "$@"
MOCK

cat >"$MOCK_BIN/lsof" <<'MOCK'
#!/usr/bin/env bash
set -eu

[[ " $* " == *" -nP "* && " $* " == *" -iTCP:8100 "* && " $* " == *" -sTCP:LISTEN "* ]] || exit 2
lsof_args="$*"
pid=""
while (( $# > 0 )); do
  if [[ "$1" == "-p" ]]; then
    pid="$2"
    shift 2
  else
    shift
  fi
done
if [[ "${MOCK_LSOF_HANG:-0}" -eq 1 ]]; then
  if [[ -z "$pid" ]]; then
    printf 'port-probe-hang\n' >>"$IOS_EVENTS"
  else
    printf 'port-owner-probe-hang\n' >>"$IOS_EVENTS"
  fi
  trap 'printf "lsof-stop\n" >>"$IOS_EVENTS"; exit 0' INT TERM
  while :; do sleep 0.05; done
fi
if [[ -z "$pid" ]]; then
  if [[ "${MOCK_PORT_OCCUPIED:-0}" -eq 1 ]]; then
    printf 'port-occupied\n' >>"$IOS_EVENTS"
    printf '99999\n'
    exit 0
  fi
  printf 'port-free\n' >>"$IOS_EVENTS"
  exit 0
fi
[[ " $lsof_args " == *" -a "* ]] || exit 2
for ((i = 0; i < 100; i++)); do
  if grep -q '^forward-start' "$IOS_EVENTS"; then
    break
  fi
  sleep 0.01
done
grep -q '^forward-start' "$IOS_EVENTS" || exit 1
if [[ "${MOCK_FORWARD_EXIT:-0}" -ne 0 ]]; then
  exit 1
fi
if [[ "${MOCK_WRONG_LISTENER_OWNER:-0}" -eq 1 ]]; then
  printf 'port-wrong-owner\n' >>"$IOS_EVENTS"
  printf '99999\n'
  exit 0
fi
printf 'port-owned\n' >>"$IOS_EVENTS"
printf '%s\n' "$pid"
MOCK

chmod +x "$MOCK_BIN/ios" "$MOCK_BIN/sudo" "$MOCK_BIN/ps" "$MOCK_BIN/lsof"

prepare_case() {
  local name="$1"
  CASE_DIR="$TEST_ROOT/$name"
  EVENTS="$CASE_DIR/events"
  FORWARD_PID_FILE="$CASE_DIR/forward.pid"
  WDA_PID_FILE="$CASE_DIR/wda.pid"
  mkdir -p "$CASE_DIR"
  : >"$EVENTS"
}

run_script() {
  local name="$1"
  shift
  prepare_case "$name"
  set +e
  env PATH="$MOCK_BIN:$PATH" IOS_EVENTS="$EVENTS" \
    IOS_FORWARD_PID_FILE="$FORWARD_PID_FILE" IOS_WDA_PID_FILE="$WDA_PID_FILE" \
    MOCK_REQUIRE_SUDO_N=1 "$@" "$SCRIPT" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"
  STATUS=$?
  set -e
}

run_script_limited() {
  local name="$1"
  local timeout="$2"
  shift 2
  prepare_case "$name"
  set +e
  env PATH="$MOCK_BIN:$PATH" IOS_EVENTS="$EVENTS" \
    IOS_FORWARD_PID_FILE="$FORWARD_PID_FILE" IOS_WDA_PID_FILE="$WDA_PID_FILE" \
    MOCK_REQUIRE_SUDO_N=1 "$@" "$SCRIPT" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr" &
  SCRIPT_PID=$!
  local deadline=$((SECONDS + timeout))
  while kill -0 "$SCRIPT_PID" 2>/dev/null && (( SECONDS < deadline )); do
    sleep 0.05
  done
  if kill -0 "$SCRIPT_PID" 2>/dev/null; then
    fail "$name did not finish within $timeout seconds"
  fi
  wait "$SCRIPT_PID"
  STATUS=$?
  SCRIPT_PID=""
  set -e
}

assert_events() {
  local expected="$1"
  diff -u <(printf '%s\n' "$expected") "$EVENTS" || fail "unexpected command sequence in $CASE_DIR"
}

assert_count() {
  local event="$1"
  local expected="$2"
  local actual
  actual="$(grep -c "^$event" "$EVENTS" || true)"
  [[ "$actual" -eq "$expected" ]] || fail "$event occurred $actual times, expected $expected"
}

run_script success
[[ "$STATUS" -eq 0 ]] || fail "successful WDA startup returned $STATUS"
assert_events "sudo-tunnel-start
tunnel-start
tunnel-ls
port-free
forward-start forward 8100 8100
port-owned
wda-run runwda --log-output=-
forward-stop
tunnel-term
tunnel-stop
sudo-tunnel-stop"
assert_count tunnel-start 1
assert_count forward-start 1

run_script tunnel-failure MOCK_TUNNEL_EXIT=1
[[ "$STATUS" -ne 0 ]] || fail "tunnel failure returned success"
assert_events "sudo-tunnel-start
tunnel-start
sudo-tunnel-stop"
if grep -q '^forward-start' "$EVENTS"; then
  fail "port forwarding started after tunnel failure"
fi

run_script forward-failure MOCK_FORWARD_EXIT=1
[[ "$STATUS" -ne 0 ]] || fail "forward failure returned success"
assert_events "sudo-tunnel-start
tunnel-start
tunnel-ls
port-free
forward-start forward 8100 8100
tunnel-term
tunnel-stop
sudo-tunnel-stop"
if grep -q '^wda-run' "$EVENTS"; then
  fail "WDA started after port forwarding failure"
fi

run_script occupied-port MOCK_PORT_OCCUPIED=1
[[ "$STATUS" -ne 0 ]] || fail "occupied port returned success"
assert_events "sudo-tunnel-start
tunnel-start
tunnel-ls
port-occupied
tunnel-term
tunnel-stop
sudo-tunnel-stop"
grep -q '8100' "$CASE_DIR/stderr" || fail "occupied-port error did not identify port 8100"
if grep -q '^forward-start' "$EVENTS"; then
  fail "port forwarding started while port 8100 was occupied"
fi

run_script wda-failure MOCK_WDA_EXIT=7
[[ "$STATUS" -eq 7 ]] || fail "WDA failure returned $STATUS instead of 7"
assert_events "sudo-tunnel-start
tunnel-start
tunnel-ls
port-free
forward-start forward 8100 8100
port-owned
wda-run runwda --log-output=-
forward-stop
tunnel-term
tunnel-stop
sudo-tunnel-stop"

run_script device-selection GO_IOS_UDID=TEST-UDID MOCK_REQUIRE_UDID=1
[[ "$STATUS" -eq 0 ]] || fail "explicit device selection returned $STATUS"
assert_events "sudo-tunnel-start
tunnel-start --udid=TEST-UDID
tunnel-ls --udid=TEST-UDID
port-free
forward-start forward --udid=TEST-UDID 8100 8100
port-owned
wda-run runwda --log-output=- --udid=TEST-UDID
forward-stop
tunnel-term
tunnel-stop
sudo-tunnel-stop"

run_script tunnel-escalation MOCK_IGNORE_TUNNEL_TERM=1
[[ "$STATUS" -eq 0 ]] || fail "tunnel cleanup escalation returned $STATUS"
assert_events "sudo-tunnel-start
tunnel-start
tunnel-ls
port-free
forward-start forward 8100 8100
port-owned
wda-run runwda --log-output=-
forward-stop
tunnel-term
tunnel-kill
sudo-tunnel-stop"

run_script cleanup-failure MOCK_SUDO_KILL_EXIT=1
[[ "$STATUS" -ne 0 ]] || fail "tunnel cleanup failure returned success"
grep -q 'cleanup' "$CASE_DIR/stderr" || fail "tunnel cleanup failure was not reported"

run_script hung-tunnel-probe MOCK_TUNNEL_LS_HANG=1
[[ "$STATUS" -ne 0 ]] || fail "hung tunnel probe returned success"
assert_events "sudo-tunnel-start
tunnel-start
tunnel-ls
tunnel-ls-stop
tunnel-term
tunnel-stop
sudo-tunnel-stop"
if grep -q '^forward-start' "$EVENTS"; then
  fail "port forwarding started after a hung tunnel probe"
fi

run_script wrong-listener-owner MOCK_WRONG_LISTENER_OWNER=1
[[ "$STATUS" -ne 0 ]] || fail "wrong listener owner returned success"
grep -q 'timed out' "$CASE_DIR/stderr" || fail "wrong listener owner did not time out"
assert_count forward-start 1
assert_count tunnel-stop 1
if grep -q '^wda-run' "$EVENTS"; then
  fail "WDA started when another PID owned port 8100"
fi

run_script stale-forward-identity MOCK_STALE_FORWARD_IDENTITY=1
[[ "$STATUS" -eq 0 ]] || fail "stale forward identity returned $STATUS"
if grep -q '^forward-stop' "$EVENTS"; then
  fail "stale forward PID was signaled"
fi
grep -q 'identity' "$CASE_DIR/stderr" || fail "stale forward identity was not reported"
assert_count tunnel-stop 1

run_script_limited forward-exited-after-ready 6 MOCK_WDA_HOLD=1 MOCK_FORWARD_EXIT_AFTER_READY=1
[[ "$STATUS" -ne 0 ]] || fail "forward exit after readiness returned success"
grep -q 'port forwarding.*exited' "$CASE_DIR/stderr" || fail "forward exit after readiness was not reported"
assert_count forward-exit 1
assert_count wda-stop 1
assert_count tunnel-stop 1

run_script_limited tunnel-exited-after-ready 6 MOCK_WDA_HOLD=1 MOCK_TUNNEL_EXIT_AFTER_READY=1
[[ "$STATUS" -ne 0 ]] || fail "tunnel exit after readiness returned success"
grep -q 'tunnel.*exited' "$CASE_DIR/stderr" || fail "tunnel exit after readiness was not reported"
assert_count tunnel-exit 1
assert_count wda-stop 1
assert_count forward-stop 1

run_script_limited hung-port-probe 5 MOCK_LSOF_HANG=1
[[ "$STATUS" -ne 0 ]] || fail "hung port probe returned success"
grep -q 'timed out checking' "$CASE_DIR/stderr" || fail "hung port probe was not reported"
assert_count lsof-stop 1
if grep -q '^forward-start' "$EVENTS"; then
  fail "port forwarding started after a hung port probe"
fi

cat >"$TEST_ROOT/signal-after-fork.env" <<'ENV'
set -T
ARMED=0
trap 'case "$BASH_COMMAND" in
  *"tunnel start"*|"\$@") ARMED=1 ;;
  *"=\$!"*) if [[ "$ARMED" -eq 1 ]]; then ARMED=0; kill -TERM $$; fi ;;
esac' DEBUG
ENV
run_script_limited fork-term 5 BASH_ENV="$TEST_ROOT/signal-after-fork.env"
[[ "$STATUS" -eq 143 ]] || fail "fork-window TERM returned $STATUS instead of 143"
for ((i = 0; i < 100; i++)); do
  if ! pgrep -f "$MOCK_BIN/sudo" >/dev/null 2>&1 \
    && ! pgrep -f "$MOCK_BIN/ios tunnel start" >/dev/null 2>&1; then
    break
  fi
  sleep 0.01
done
if pgrep -f "$MOCK_BIN/sudo" >/dev/null 2>&1 \
  || pgrep -f "$MOCK_BIN/ios tunnel start" >/dev/null 2>&1; then
  fail "fork-window TERM orphaned the sudo wrapper or tunnel"
fi

prepare_case script-term
set +e
env PATH="$MOCK_BIN:$PATH" IOS_EVENTS="$EVENTS" \
  IOS_FORWARD_PID_FILE="$FORWARD_PID_FILE" IOS_WDA_PID_FILE="$WDA_PID_FILE" \
  MOCK_REQUIRE_SUDO_N=1 MOCK_WDA_HOLD=1 "$SCRIPT" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr" &
SCRIPT_PID=$!
for ((i = 0; i < 200; i++)); do
  if [[ -s "$WDA_PID_FILE" ]]; then
    break
  fi
  sleep 0.01
done
[[ -s "$WDA_PID_FILE" ]] || fail "WDA did not start before signal test"
kill -TERM "$SCRIPT_PID"
for ((i = 0; i < 200; i++)); do
  if ! kill -0 "$SCRIPT_PID" 2>/dev/null; then
    break
  fi
  sleep 0.01
done
if kill -0 "$SCRIPT_PID" 2>/dev/null; then
  fail "script did not exit within 2 seconds after TERM"
fi
wait "$SCRIPT_PID"
STATUS=$?
SCRIPT_PID=""
set -e
[[ "$STATUS" -eq 143 ]] || fail "script TERM returned $STATUS instead of 143"
assert_events "sudo-tunnel-start
tunnel-start
tunnel-ls
port-free
forward-start forward 8100 8100
port-owned
wda-run runwda --log-output=-
wda-stop
forward-stop
tunnel-term
tunnel-stop
sudo-tunnel-stop"

prepare_case startup-term
set +e
env PATH="$MOCK_BIN:$PATH" IOS_EVENTS="$EVENTS" \
  IOS_FORWARD_PID_FILE="$FORWARD_PID_FILE" IOS_WDA_PID_FILE="$WDA_PID_FILE" \
  MOCK_REQUIRE_SUDO_N=1 MOCK_DELAY_SUDO_PS=1 "$SCRIPT" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr" &
SCRIPT_PID=$!
for ((i = 0; i < 400; i++)); do
  if grep -q '^tunnel-start' "$EVENTS"; then
    break
  fi
  sleep 0.01
done
grep -q '^tunnel-start' "$EVENTS" || fail "tunnel did not start before startup signal test"
kill -TERM "$SCRIPT_PID"
for ((i = 0; i < 400; i++)); do
  if ! kill -0 "$SCRIPT_PID" 2>/dev/null; then
    break
  fi
  sleep 0.01
done
if kill -0 "$SCRIPT_PID" 2>/dev/null; then
  fail "script did not exit within 4 seconds after startup TERM"
fi
wait "$SCRIPT_PID"
STATUS=$?
SCRIPT_PID=""
set -e
[[ "$STATUS" -eq 143 ]] || fail "startup TERM returned $STATUS instead of 143"
assert_events "sudo-tunnel-start
tunnel-start
tunnel-term
tunnel-stop
sudo-tunnel-stop"

prepare_case script-term-escalation
set +e
env PATH="$MOCK_BIN:$PATH" IOS_EVENTS="$EVENTS" \
  IOS_FORWARD_PID_FILE="$FORWARD_PID_FILE" IOS_WDA_PID_FILE="$WDA_PID_FILE" \
  MOCK_REQUIRE_SUDO_N=1 MOCK_WDA_HOLD=1 MOCK_IGNORE_WDA_TERM=1 \
  MOCK_IGNORE_FORWARD_TERM=1 "$SCRIPT" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr" &
SCRIPT_PID=$!
for ((i = 0; i < 200; i++)); do
  if [[ -s "$WDA_PID_FILE" ]]; then
    break
  fi
  sleep 0.01
done
[[ -s "$WDA_PID_FILE" ]] || fail "WDA did not start before escalation signal test"
kill -TERM "$SCRIPT_PID"
for ((i = 0; i < 200; i++)); do
  if grep -q '^wda-ignore-term' "$EVENTS"; then
    break
  fi
  sleep 0.01
done
grep -q '^wda-ignore-term' "$EVENTS" || fail "WDA cleanup did not begin before second signal"
kill -TERM "$SCRIPT_PID"
for ((i = 0; i < 600; i++)); do
  if ! kill -0 "$SCRIPT_PID" 2>/dev/null; then
    break
  fi
  sleep 0.01
done
if kill -0 "$SCRIPT_PID" 2>/dev/null; then
  fail "script did not finish bounded cleanup after TERM"
fi
wait "$SCRIPT_PID"
STATUS=$?
SCRIPT_PID=""
set -e
[[ "$STATUS" -eq 143 ]] || fail "escalation TERM returned $STATUS instead of 143"
assert_events "sudo-tunnel-start
tunnel-start
tunnel-ls
port-free
forward-start forward 8100 8100
port-owned
wda-run runwda --log-output=-
wda-ignore-term
forward-ignore-term
tunnel-term
tunnel-stop
sudo-tunnel-stop"
if kill -0 "$(cat "$WDA_PID_FILE")" 2>/dev/null; then
  fail "TERM-resistant WDA process survived cleanup"
fi
if kill -0 "$(cat "$FORWARD_PID_FILE")" 2>/dev/null; then
  fail "TERM-resistant forward process survived cleanup"
fi

printf 'PASS: start-wda lifecycle tests\n'
