#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  printf 'ERROR: start-wda.sh requires macOS.\n' >&2
  exit 1
fi

IOS_BIN="$(command -v ios || true)"
if [[ -z "$IOS_BIN" ]]; then
  printf 'ERROR: ios CLI not found. Install go-ios and ensure ios is on PATH.\n' >&2
  exit 1
fi
SUDO_BIN="$(command -v sudo || true)"
if [[ -z "$SUDO_BIN" ]]; then
  printf 'ERROR: sudo not found.\n' >&2
  exit 1
fi
if ! command -v lsof >/dev/null 2>&1; then
  printf 'ERROR: lsof not found.\n' >&2
  exit 1
fi

IOS_ARGS=()
if [[ -n "${GO_IOS_UDID:-}" ]]; then
  IOS_ARGS=("--udid=$GO_IOS_UDID")
fi

LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ios-wda.XXXXXX")"
TUNNEL_PID_FILE="$LOG_DIR/tunnel.pid"
TUNNEL_WRAPPER_PID=""
TUNNEL_WRAPPER_START_TIME=""
TUNNEL_WRAPPER_COMMAND=""
TUNNEL_PID=""
TUNNEL_START_TIME=""
FORWARD_PID=""
FORWARD_START_TIME=""
FORWARD_COMMAND=""
WDA_PID=""
WDA_START_TIME=""
WDA_COMMAND=""
PROBE_PID=""
PROBE_START_TIME=""
PROBE_COMMAND=""
BOUNDED_PID=""
BOUNDED_START_TIME=""
BOUNDED_COMMAND=""
BOUNDED_OUTPUT=""
PENDING_SIGNAL=""
CAPTURED_START_TIME=""
CAPTURED_COMMAND=""
CLEANUP_TIMEOUT=2
COMMAND_TIMEOUT=2
PROBE_TIMEOUT=2
FORWARD_READY_TIMEOUT=5

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

process_command() {
  trim "$(ps -ww -p "$1" -o command= 2>/dev/null || true)"
}

process_start_time() {
  trim "$(ps -ww -p "$1" -o lstart= 2>/dev/null || true)"
}

process_parent() {
  trim "$(ps -ww -p "$1" -o ppid= 2>/dev/null || true)"
}

capture_child_identity() {
  local pid="$1"
  local pattern="$2"
  local deadline=$((SECONDS + 1))
  local command started parent
  while kill -0 "$pid" 2>/dev/null; do
    command="$(process_command "$pid")"
    started="$(process_start_time "$pid")"
    parent="$(process_parent "$pid")"
    if [[ -n "$started" && "$parent" == "$$" && "$command" == *"$pattern"* ]]; then
      CAPTURED_START_TIME="$started"
      CAPTURED_COMMAND="$command"
      return 0
    fi
    if (( SECONDS >= deadline )); then
      if [[ -n "$started" && "$parent" == "$$" ]]; then
        CAPTURED_START_TIME="$started"
        CAPTURED_COMMAND="$command"
        return 0
      fi
      return 1
    fi
    sleep 0.01
  done
  return 1
}

child_is_expected() {
  local pid="$1"
  local started="$2"
  local command="$3"
  [[ -n "$pid" && -n "$started" && -n "$command" ]] || return 1
  [[ "$(process_start_time "$pid")" == "$started" ]] || return 1
  [[ "$(process_command "$pid")" == "$command" ]] || return 1
  [[ "$(process_parent "$pid")" == "$$" ]]
}

wait_for_child_exit() {
  local pid="$1"
  local started="$2"
  local command="$3"
  local deadline=$((SECONDS + CLEANUP_TIMEOUT))
  while child_is_expected "$pid" "$started" "$command"; do
    (( SECONDS < deadline )) || return 1
    sleep 0.1
  done
}

terminate_child() {
  local pid="$1"
  local name="$2"
  local started="$3"
  local command="$4"
  [[ -n "$pid" ]] || return 0
  if [[ -z "$started" || -z "$command" ]]; then
    started="$(process_start_time "$pid")"
    command="$(process_command "$pid")"
    if [[ -z "$started" || "$(process_parent "$pid")" != "$$" ]]; then
      if ! kill -0 "$pid" 2>/dev/null; then
        wait "$pid" 2>/dev/null || true
      fi
      return 0
    fi
  fi
  if ! child_is_expected "$pid" "$started" "$command"; then
    if kill -0 "$pid" 2>/dev/null; then
      printf 'WARNING: not signaling %s process %s because its identity changed.\n' "$name" "$pid" >&2
    else
      wait "$pid" 2>/dev/null || true
    fi
    return 0
  fi
  if ! kill -TERM "$pid" 2>/dev/null; then
    if child_is_expected "$pid" "$started" "$command"; then
      printf 'ERROR: failed to terminate %s process %s.\n' "$name" "$pid" >&2
      return 1
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid" 2>/dev/null || true
    fi
    return 0
  fi
  if ! wait_for_child_exit "$pid" "$started" "$command"; then
    if ! child_is_expected "$pid" "$started" "$command"; then
      if ! kill -0 "$pid" 2>/dev/null; then
        wait "$pid" 2>/dev/null || true
      fi
      return 0
    fi
    if ! kill -KILL "$pid" 2>/dev/null; then
      if child_is_expected "$pid" "$started" "$command"; then
        printf 'ERROR: failed to kill %s process %s.\n' "$name" "$pid" >&2
        return 1
      fi
      if ! kill -0 "$pid" 2>/dev/null; then
        wait "$pid" 2>/dev/null || true
      fi
      return 0
    fi
    if ! wait_for_child_exit "$pid" "$started" "$command"; then
      printf 'ERROR: %s process %s did not exit.\n' "$name" "$pid" >&2
      return 1
    fi
  fi
  wait "$pid" 2>/dev/null || true
}

start_child() {
  local destination="$1"
  shift
  local pid
  PENDING_SIGNAL=""
  trap 'PENDING_SIGNAL=130' INT
  trap 'PENDING_SIGNAL=143' TERM
  "$@" &
  pid=$!
  printf -v "$destination" '%s' "$pid"
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if [[ -n "$PENDING_SIGNAL" ]]; then
    exit "$PENDING_SIGNAL"
  fi
}

run_bounded() {
  local timeout="$1"
  shift
  local output_file="$LOG_DIR/bounded-command.out"
  local status deadline
  BOUNDED_PID=""
  BOUNDED_START_TIME=""
  BOUNDED_COMMAND=""
  BOUNDED_OUTPUT=""
  start_child BOUNDED_PID "$@" >"$output_file" 2>/dev/null
  if capture_child_identity "$BOUNDED_PID" "$1"; then
    BOUNDED_START_TIME="$CAPTURED_START_TIME"
    BOUNDED_COMMAND="$CAPTURED_COMMAND"
  fi
  if [[ -n "$BOUNDED_START_TIME" && -n "$BOUNDED_COMMAND" ]]; then
    deadline=$((SECONDS + timeout))
    while child_is_expected "$BOUNDED_PID" "$BOUNDED_START_TIME" "$BOUNDED_COMMAND" \
      && (( SECONDS < deadline )); do
      sleep 0.05
    done
    if child_is_expected "$BOUNDED_PID" "$BOUNDED_START_TIME" "$BOUNDED_COMMAND"; then
      terminate_child "$BOUNDED_PID" "bounded command" "$BOUNDED_START_TIME" "$BOUNDED_COMMAND" || true
      BOUNDED_PID=""
      BOUNDED_START_TIME=""
      BOUNDED_COMMAND=""
      return 124
    fi
  fi
  status=0
  wait "$BOUNDED_PID" 2>/dev/null || status=$?
  BOUNDED_OUTPUT="$(<"$output_file")"
  BOUNDED_PID=""
  BOUNDED_START_TIME=""
  BOUNDED_COMMAND=""
  return "$status"
}

tunnel_matches_command() {
  local command
  local expected="$IOS_BIN tunnel start"
  if (( ${#IOS_ARGS[@]} > 0 )); then
    expected+=" ${IOS_ARGS[*]}"
  fi
  command="$(process_command "$TUNNEL_PID")"
  [[ "$command" == *"$expected"* ]]
}

tunnel_is_expected() {
  local started
  [[ -n "$TUNNEL_PID" && -n "$TUNNEL_START_TIME" ]] || return 1
  tunnel_matches_command || return 1
  started="$(process_start_time "$TUNNEL_PID")"
  [[ "$started" == "$TUNNEL_START_TIME" ]]
}

load_tunnel_pid() {
  local pid
  if [[ -z "$TUNNEL_PID" && -s "$TUNNEL_PID_FILE" ]]; then
    read -r pid <"$TUNNEL_PID_FILE" || true
    if [[ "$pid" =~ ^[0-9]+$ ]]; then
      TUNNEL_PID="$pid"
    fi
  fi
}

wait_for_tunnel_pid() {
  local deadline=$((SECONDS + 1))
  while [[ -z "$TUNNEL_PID" ]] && (( SECONDS < deadline )); do
    load_tunnel_pid
    [[ -n "$TUNNEL_PID" ]] && return 0
    sleep 0.01
  done
  load_tunnel_pid
}

terminate_tunnel() {
  local status=0
  local started
  wait_for_tunnel_pid
  if [[ -n "$TUNNEL_PID" && -z "$TUNNEL_START_TIME" ]] && tunnel_matches_command; then
    started="$(process_start_time "$TUNNEL_PID")"
    TUNNEL_START_TIME="$started"
  fi
  if [[ -n "$TUNNEL_PID" ]]; then
    if tunnel_is_expected; then
      if ! "$SUDO_BIN" -n kill "$TUNNEL_PID" 2>/dev/null; then
        printf 'ERROR: tunnel cleanup failed: could not terminate process %s; sudo may require re-authentication.\n' "$TUNNEL_PID" >&2
        status=1
      else
        local deadline=$((SECONDS + CLEANUP_TIMEOUT))
        while tunnel_is_expected && (( SECONDS < deadline )); do
          sleep 0.1
        done
        if tunnel_is_expected; then
          if ! "$SUDO_BIN" -n kill -KILL "$TUNNEL_PID" 2>/dev/null; then
            printf 'ERROR: tunnel cleanup failed: could not kill process %s; sudo may require re-authentication.\n' "$TUNNEL_PID" >&2
            status=1
          else
            deadline=$((SECONDS + CLEANUP_TIMEOUT))
            while tunnel_is_expected && (( SECONDS < deadline )); do
              sleep 0.1
            done
            if tunnel_is_expected; then
              printf 'ERROR: iOS tunnel process %s did not exit.\n' "$TUNNEL_PID" >&2
              status=1
            fi
          fi
        fi
      fi
    elif kill -0 "$TUNNEL_PID" 2>/dev/null; then
      printf 'ERROR: refusing to signal unverified process %s from tunnel.pid.\n' "$TUNNEL_PID" >&2
      status=1
    fi
  fi
  if [[ -n "$TUNNEL_WRAPPER_PID" ]]; then
    terminate_child "$TUNNEL_WRAPPER_PID" "sudo tunnel wrapper" \
      "$TUNNEL_WRAPPER_START_TIME" "$TUNNEL_WRAPPER_COMMAND" || status=1
  fi
  return "$status"
}

cleanup() {
  local status=$?
  local cleanup_failed=0
  trap '' INT TERM
  trap - EXIT
  terminate_child "$BOUNDED_PID" "bounded command" "$BOUNDED_START_TIME" "$BOUNDED_COMMAND" || cleanup_failed=1
  terminate_child "$PROBE_PID" "tunnel probe" "$PROBE_START_TIME" "$PROBE_COMMAND" || cleanup_failed=1
  terminate_child "$WDA_PID" "WDA" "$WDA_START_TIME" "$WDA_COMMAND" || cleanup_failed=1
  terminate_child "$FORWARD_PID" "port forwarding" "$FORWARD_START_TIME" "$FORWARD_COMMAND" || cleanup_failed=1
  terminate_tunnel || cleanup_failed=1
  if (( status == 0 && cleanup_failed != 0 )); then
    status=1
  fi
  if [[ "$status" -ne 0 ]]; then
    printf 'WDA startup failed. Logs: %s\n' "$LOG_DIR" >&2
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

probe_tunnel() {
  local status
  PROBE_PID=""
  PROBE_START_TIME=""
  PROBE_COMMAND=""
  start_child PROBE_PID "$IOS_BIN" tunnel ls ${IOS_ARGS[@]+"${IOS_ARGS[@]}"} >/dev/null 2>&1
  if capture_child_identity "$PROBE_PID" "$IOS_BIN tunnel ls"; then
    PROBE_START_TIME="$CAPTURED_START_TIME"
    PROBE_COMMAND="$CAPTURED_COMMAND"
    local deadline=$((SECONDS + PROBE_TIMEOUT))
    while child_is_expected "$PROBE_PID" "$PROBE_START_TIME" "$PROBE_COMMAND" \
      && (( SECONDS < deadline )); do
      sleep 0.05
    done
    if child_is_expected "$PROBE_PID" "$PROBE_START_TIME" "$PROBE_COMMAND"; then
      terminate_child "$PROBE_PID" "tunnel probe" "$PROBE_START_TIME" "$PROBE_COMMAND" || true
      PROBE_PID=""
      PROBE_START_TIME=""
      PROBE_COMMAND=""
      return 124
    fi
  fi
  status=0
  wait "$PROBE_PID" 2>/dev/null || status=$?
  PROBE_PID=""
  PROBE_START_TIME=""
  PROBE_COMMAND=""
  return "$status"
}

wait_for_tunnel() {
  local deadline=$((SECONDS + 30))
  local started probe_status
  while (( SECONDS < deadline )); do
    load_tunnel_pid
    if [[ -n "$TUNNEL_PID" && -z "$TUNNEL_START_TIME" ]] && tunnel_matches_command; then
      started="$(process_start_time "$TUNNEL_PID")"
      if [[ -n "$started" ]]; then
        TUNNEL_START_TIME="$started"
      fi
    fi
    if [[ -n "$TUNNEL_START_TIME" ]] && ! tunnel_is_expected; then
      printf 'ERROR: iOS tunnel exited before becoming ready.\n' >&2
      return 1
    fi
    if ! kill -0 "$TUNNEL_WRAPPER_PID" 2>/dev/null && ! tunnel_is_expected; then
      printf 'ERROR: iOS tunnel exited before becoming ready.\n' >&2
      return 1
    fi
    if tunnel_is_expected; then
      if probe_tunnel; then
        return 0
      else
        probe_status=$?
      fi
      if (( probe_status == 124 )); then
        printf 'ERROR: timed out probing the iOS tunnel.\n' >&2
        return 1
      fi
    fi
    sleep 0.2
  done
  printf 'ERROR: timed out waiting for the iOS tunnel.\n' >&2
  return 1
}

listener_pids() {
  local status=0
  run_bounded "$COMMAND_TIMEOUT" lsof -nP -iTCP:8100 -sTCP:LISTEN -t || status=$?
  if (( status == 124 )); then
    return 124
  fi
  if (( status > 1 )); then
    return "$status"
  fi
  return 0
}

wait_for_forward() {
  local deadline=$((SECONDS + FORWARD_READY_TIMEOUT))
  local listeners
  while (( SECONDS < deadline )); do
    if ! kill -0 "$FORWARD_PID" 2>/dev/null; then
      printf 'ERROR: port forwarding 8100 exited before becoming ready.\n' >&2
      return 1
    fi
    run_bounded "$COMMAND_TIMEOUT" lsof -nP -a -p "$FORWARD_PID" -iTCP:8100 -sTCP:LISTEN -t || true
    listeners="$BOUNDED_OUTPUT"
    if grep -qx "$FORWARD_PID" <<<"$listeners"; then
      return 0
    fi
    sleep 0.2
  done
  printf 'ERROR: timed out waiting for forwarding on localhost:8100.\n' >&2
  return 1
}

wait_for_wda() {
  local status
  while child_is_expected "$WDA_PID" "$WDA_START_TIME" "$WDA_COMMAND"; do
    if ! tunnel_is_expected; then
      printf 'ERROR: iOS tunnel exited after WDA startup.\n' >&2
      return 1
    fi
    if ! child_is_expected "$FORWARD_PID" "$FORWARD_START_TIME" "$FORWARD_COMMAND"; then
      printf 'ERROR: port forwarding 8100 exited after WDA startup.\n' >&2
      return 1
    fi
    sleep 0.2
  done
  status=0
  wait "$WDA_PID" 2>/dev/null || status=$?
  return "$status"
}

printf 'Logs: %s\n' "$LOG_DIR"
start_child TUNNEL_WRAPPER_PID "$SUDO_BIN" /bin/sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$TUNNEL_PID_FILE" \
  "$IOS_BIN" tunnel start ${IOS_ARGS[@]+"${IOS_ARGS[@]}"} >"$LOG_DIR/tunnel.log" 2>&1
if capture_child_identity "$TUNNEL_WRAPPER_PID" "$SUDO_BIN"; then
  TUNNEL_WRAPPER_START_TIME="$CAPTURED_START_TIME"
  TUNNEL_WRAPPER_COMMAND="$CAPTURED_COMMAND"
fi
wait_for_tunnel

if ! listener_pids; then
  printf 'ERROR: timed out checking localhost:8100 with lsof.\n' >&2
  exit 1
fi

if [[ -n "$BOUNDED_OUTPUT" ]]; then
  printf 'ERROR: localhost:8100 is already in use; stop the existing listener or choose another workflow.\n' >&2
  exit 1
fi

start_child FORWARD_PID "$IOS_BIN" forward ${IOS_ARGS[@]+"${IOS_ARGS[@]}"} 8100 8100 >"$LOG_DIR/forward.log" 2>&1
if capture_child_identity "$FORWARD_PID" "$IOS_BIN forward"; then
  FORWARD_START_TIME="$CAPTURED_START_TIME"
  FORWARD_COMMAND="$CAPTURED_COMMAND"
fi
wait_for_forward

printf 'Starting WDA. Check readiness with: curl -fsS http://localhost:8100/status\n'
start_child WDA_PID "$IOS_BIN" runwda --log-output=- ${IOS_ARGS[@]+"${IOS_ARGS[@]}"}
if capture_child_identity "$WDA_PID" "$IOS_BIN runwda"; then
  WDA_START_TIME="$CAPTURED_START_TIME"
  WDA_COMMAND="$CAPTURED_COMMAND"
fi
wait_for_wda
