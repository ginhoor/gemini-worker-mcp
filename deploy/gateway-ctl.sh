#!/usr/bin/env bash
set -euo pipefail

# Helper script for building, rendering LaunchAgent plist, gracefully starting/stopping,
# and mounting Tailnet-only Tailscale Serve for gemini-worker-gateway (P2).
#
# Security invariants:
#   - Loopback-only binding (127.0.0.1 or ::1); rejects 0.0.0.0 / non-loopback hosts.
#   - Tailnet-only `tailscale serve` ONLY; hard-refuses `tailscale funnel` or any public exposure.
#   - Graceful SIGTERM drain with PID verification & startup-failure rollback (never uses killall
#     or broad pkill, never touches /Applications/Gemini Worker.app or queue.sqlite).

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

find_go_bin() {
  if [ -n "${GO_BIN:-}" ]; then
    printf '%s\n' "$GO_BIN"
    return 0
  fi
  if command -v go >/dev/null 2>&1; then
    command -v go
    return 0
  fi
  local cand
  for cand in /opt/homebrew/bin/go /usr/local/bin/go; do
    if [ -x "$cand" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

LABEL="io.github.ginhoor.gemini-worker-gateway"
DEFAULT_HOST="127.0.0.1"
DEFAULT_PORT="18489"
DEFAULT_DATA_DIR="${GEMINI_WORKER_DATA_DIR:-$HOME/Library/Application Support/Gemini Worker}"
if [ -x "$REPO_ROOT/gemini-worker-gateway" ]; then
  DEFAULT_BIN_PATH="$REPO_ROOT/gemini-worker-gateway"
else
  DEFAULT_BIN_PATH="$REPO_ROOT/gateway/bin/gemini-worker-gateway"
fi
DEFAULT_PID_FILE="$DEFAULT_DATA_DIR/gateway.pid"
DEFAULT_LOG_DIR="$HOME/Library/Logs/gemini-worker-gateway"

usage() {
  cat <<'EOF'
Usage: deploy/gateway-ctl.sh <command> [options]

Commands:
  build [--out PATH]                       Build pure-Go gemini-worker-gateway binary
  render-plist --out PATH [--bin PATH] [--data-dir DIR] [--log-dir DIR]
                                           Render LaunchAgent plist from template (does NOT load it)
  start [--bin PATH] [--host 127.0.0.1|::1] [--port 18489] [--data-dir DIR] [--pid-file PATH] [--trust-proxy]
                                           Start gateway daemon in background with PID tracking
  stop [--pid-file PATH] [--timeout 15]    Gracefully stop tracked gateway PID via SIGTERM (anti-orphan)
  status [--pid-file PATH] [--host 127.0.0.1] [--port 18489]
                                           Check tracked PID and /healthz liveness
  tailscale-serve <on|off|status> [--port 18489] [--https-port 443]
                                           Manage tailnet-only `tailscale serve` reverse proxy
                                           (Tailscale Funnel is unconditionally forbidden)
EOF
}

require_opt_val() {
  local flag="$1" argc="$2"
  if [ "$argc" -lt 2 ]; then
    echo "ERROR: missing value for option '$flag'." >&2
    return 2
  fi
}

validate_loopback_host() {
  local host="$1"
  case "$host" in
    127.0.0.1|::1|localhost) return 0 ;;
    *)
      echo "ERROR: refusing non-loopback host '$host'. Only 127.0.0.1, ::1, or localhost is permitted." >&2
      return 1
      ;;
  esac
}

format_url_host() {
  local host="$1"
  case "$host" in
    *:*) printf '[%s]' "$host" ;;
    *) printf '%s' "$host" ;;
  esac
}

validate_port() {
  local port="$1"
  if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
    echo "ERROR: invalid port '$port' (must be 1..65535)." >&2
    return 1
  fi
}

validate_positive_int() {
  local name="$1" val="$2"
  if ! [[ "$val" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: invalid $name '$val' (must be a positive integer)." >&2
    return 2
  fi
}

reject_funnel_args() {
  local arg lower prev_tailscale=0
  for arg in "$@"; do
    lower="$(printf '%s' "$arg" | tr '[:upper:]' '[:lower:]')"
    if [ "$prev_tailscale" -eq 1 ]; then
      prev_tailscale=0
      if [ "$lower" = "funnel" ]; then
        echo "ERROR: Tailscale Funnel / public internet exposure is strictly forbidden. Use tailnet-only 'tailscale-serve'." >&2
        return 1
      fi
      continue
    fi
    case "$lower" in
      funnel|--funnel|--funnel=*|-funnel|-funnel=*|--tailscale=funnel|-tailscale=funnel)
        echo "ERROR: Tailscale Funnel / public internet exposure is strictly forbidden. Use tailnet-only 'tailscale-serve'." >&2
        return 1
        ;;
      --tailscale|-tailscale)
        prev_tailscale=1
        ;;
      --allow-remote-bind|--allow-remote-bind=*|-allow-remote-bind|-allow-remote-bind=*)
        echo "ERROR: --allow-remote-bind is strictly forbidden. Gateway binds loopback only." >&2
        return 1
        ;;
    esac
  done
}

find_tailscale() {
  local cand
  if command -v tailscale >/dev/null 2>&1; then
    command -v tailscale
    return 0
  fi
  for cand in /opt/homebrew/bin/tailscale /usr/local/bin/tailscale /Applications/Tailscale.app/Contents/MacOS/Tailscale; do
    if [ -x "$cand" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

cmd_build() {
  local out="$DEFAULT_BIN_PATH"
  while [ $# -gt 0 ]; do
    case "$1" in
      --out) require_opt_val "$1" $#; out="$2"; shift 2 ;;
      *) echo "ERROR: unknown build option '$1'" >&2; return 2 ;;
    esac
  done
  if [ ! -f "$REPO_ROOT/gateway/go.mod" ]; then
    echo "ERROR: gateway/go.mod not found under '$REPO_ROOT' (prebuilt release archives already include gemini-worker-gateway)." >&2
    return 1
  fi
  local go_bin
  go_bin="$(find_go_bin || true)"
  if [ -z "$go_bin" ] || [ ! -x "$go_bin" ]; then
    echo "ERROR: Go toolchain not found (checked GO_BIN, PATH, /opt/homebrew/bin/go, /usr/local/bin/go)." >&2
    return 1
  fi
  local ldflags="-s -w"
  if [ -f "$REPO_ROOT/VERSION" ]; then
    local ver
    ver="$(tr -d ' \t\r\n' < "$REPO_ROOT/VERSION")"
    if [ -n "$ver" ]; then
      ldflags="-s -w -X github.com/ginhoor/gemini-worker-mcp/gateway/internal/config.DefaultVersion=${ver#v}"
    fi
  fi
  mkdir -p "$(dirname "$out")"
  (cd "$REPO_ROOT/gateway" && CGO_ENABLED=0 "$go_bin" build -trimpath -ldflags "$ldflags" -o "$out" ./cmd/gemini-worker-gateway)
  chmod 755 "$out"
  echo "Built $out"
}

cmd_render_plist() {
  local out="" bin_path="$DEFAULT_BIN_PATH" data_dir="$DEFAULT_DATA_DIR" log_dir="$DEFAULT_LOG_DIR"
  while [ $# -gt 0 ]; do
    case "$1" in
      --out) require_opt_val "$1" $#; out="$2"; shift 2 ;;
      --bin) require_opt_val "$1" $#; bin_path="$2"; shift 2 ;;
      --data-dir) require_opt_val "$1" $#; data_dir="$2"; shift 2 ;;
      --log-dir) require_opt_val "$1" $#; log_dir="$2"; shift 2 ;;
      *) echo "ERROR: unknown render-plist option '$1'" >&2; return 2 ;;
    esac
  done
  if [ -z "$out" ]; then
    echo "ERROR: --out PATH is required for render-plist." >&2
    return 2
  fi
  local tmpl="$SCRIPT_DIR/${LABEL}.plist.template"
  local work_dir
  work_dir="$(dirname "$bin_path")"
  mkdir -p "$(dirname "$out")"
  mkdir -p "$log_dir"
  chmod 700 "$log_dir"
  python3 - "$tmpl" "$out" "$HOME" "$bin_path" "$data_dir" "$log_dir" "$work_dir" <<'PY'
import pathlib, sys
from xml.sax.saxutils import escape

tmpl, out, home, bin_path, data_dir, log_dir, work_dir = sys.argv[1:]
text = pathlib.Path(tmpl).read_text(encoding="utf-8")
for k, v in [
    ("__HOME__", home),
    ("__BINARY_PATH__", bin_path),
    ("__DATA_DIR__", data_dir),
    ("__LOG_DIR__", log_dir),
    ("__WORK_DIR__", work_dir),
]:
    text = text.replace(k, escape(v))
pathlib.Path(out).write_text(text, encoding="utf-8")
PY
  chmod 600 "$out"
  echo "Rendered plist to $out (ensured log dir $log_dir; plist not loaded — review before launchctl bootstrap)."
}

is_gateway_pid_alive() {
  local pid="$1"
  [ -n "$pid" ] && [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  local comm
  comm="$(ps -p "$pid" -o comm= 2>/dev/null | tr -d '[:space:]' || true)"
  case "$comm" in
    *gemini-worker-gateway*) return 0 ;;
    *) return 1 ;;
  esac
}

stop_verified_pid() {
  local pid="$1" timeout_sec="$2"
  if ! is_gateway_pid_alive "$pid"; then
    return 0
  fi
  kill -TERM "$pid" 2>/dev/null || true
  local elapsed=0
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$elapsed" -ge "$timeout_sec" ]; then
      echo "Graceful drain exceeded ${timeout_sec}s; sending SIGKILL to pid=$pid." >&2
      kill -KILL "$pid" 2>/dev/null || true
      break
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
}

cmd_start() {
  local bin_path="$DEFAULT_BIN_PATH" host="$DEFAULT_HOST" port="$DEFAULT_PORT"
  local data_dir="$DEFAULT_DATA_DIR" pid_file="" trust_proxy=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --bin) require_opt_val "$1" $#; bin_path="$2"; shift 2 ;;
      --host) require_opt_val "$1" $#; host="$2"; shift 2 ;;
      --port) require_opt_val "$1" $#; port="$2"; shift 2 ;;
      --data-dir) require_opt_val "$1" $#; data_dir="$2"; shift 2 ;;
      --pid-file) require_opt_val "$1" $#; pid_file="$2"; shift 2 ;;
      --trust-proxy) trust_proxy=1; shift ;;
      *) echo "ERROR: unknown start option '$1'" >&2; return 2 ;;
    esac
  done
  validate_loopback_host "$host"
  validate_port "$port"
  local url_host
  url_host="$(format_url_host "$host")"
  if [ -z "$pid_file" ]; then
    pid_file="$data_dir/gateway.pid"
  fi
  if [ ! -x "$bin_path" ]; then
    echo "ERROR: gateway binary not found or not executable at '$bin_path'. Run 'build' first." >&2
    return 1
  fi
  mkdir -p "$data_dir"
  chmod 700 "$data_dir"

  if [ -f "$pid_file" ]; then
    local existing_pid
    existing_pid="$(cat "$pid_file" 2>/dev/null || true)"
    if is_gateway_pid_alive "$existing_pid"; then
      echo "Gateway already running (pid=$existing_pid)."
      return 0
    fi
    rm -f "$pid_file"
  fi

  local args=(serve --host "$host" --port "$port" --data-dir "$data_dir")
  if [ "$trust_proxy" -eq 1 ]; then
    args+=(--trust-proxy)
  fi
  local err_log="$data_dir/gateway-stderr.log"
  umask 077
  nohup "$bin_path" "${args[@]}" >/dev/null 2>"$err_log" </dev/null &
  local new_pid=$!
  printf '%s\n' "$new_pid" > "$pid_file"
  chmod 600 "$pid_file"

  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if ! kill -0 "$new_pid" 2>/dev/null; then
      rm -f "$pid_file"
      echo "ERROR: gateway exited early. Check $err_log." >&2
      return 1
    fi
    if curl -gsf "http://${url_host}:${port}/healthz" >/dev/null 2>&1; then
      echo "Started gemini-worker-gateway (pid=$new_pid, addr=${url_host}:${port})."
      return 0
    fi
    sleep 0.2
  done

  # Roll back on health-probe timeout to guarantee zero orphan processes.
  echo "ERROR: /healthz did not respond within 2s; rolling back pid=$new_pid." >&2
  stop_verified_pid "$new_pid" 5
  rm -f "$pid_file"
  return 1
}

cmd_stop() {
  local pid_file="$DEFAULT_PID_FILE" timeout_sec=15
  while [ $# -gt 0 ]; do
    case "$1" in
      --pid-file) require_opt_val "$1" $#; pid_file="$2"; shift 2 ;;
      --timeout) require_opt_val "$1" $#; timeout_sec="$2"; shift 2 ;;
      *) echo "ERROR: unknown stop option '$1'" >&2; return 2 ;;
    esac
  done
  validate_positive_int "--timeout" "$timeout_sec"
  if [ ! -f "$pid_file" ]; then
    echo "Gateway is not running (no pid file at $pid_file)."
    return 0
  fi
  local pid
  pid="$(cat "$pid_file" 2>/dev/null || true)"
  if ! is_gateway_pid_alive "$pid"; then
    rm -f "$pid_file"
    echo "Removed stale pid file (process not running)."
    return 0
  fi

  stop_verified_pid "$pid" "$timeout_sec"
  rm -f "$pid_file"
  echo "Stopped gemini-worker-gateway (pid=$pid)."
}

cmd_status() {
  local pid_file="$DEFAULT_PID_FILE" host="$DEFAULT_HOST" port="$DEFAULT_PORT"
  while [ $# -gt 0 ]; do
    case "$1" in
      --pid-file) require_opt_val "$1" $#; pid_file="$2"; shift 2 ;;
      --host) require_opt_val "$1" $#; host="$2"; shift 2 ;;
      --port) require_opt_val "$1" $#; port="$2"; shift 2 ;;
      *) echo "ERROR: unknown status option '$1'" >&2; return 2 ;;
    esac
  done
  validate_loopback_host "$host"
  validate_port "$port"
  local url_host
  url_host="$(format_url_host "$host")"
  local pid="none"
  if [ -f "$pid_file" ]; then
    local cand
    cand="$(cat "$pid_file" 2>/dev/null || true)"
    if is_gateway_pid_alive "$cand"; then
      pid="$cand"
    fi
  fi
  local health="unreachable"
  if curl -gsf "http://${url_host}:${port}/healthz" >/dev/null 2>&1; then
    health="ok"
  fi
  echo "pid=$pid addr=${url_host}:${port} healthz=$health"
  [ "$health" = "ok" ]
}

cmd_tailscale_serve() {
  if [ $# -lt 1 ]; then
    echo "Usage: deploy/gateway-ctl.sh tailscale-serve <on|off|status> [--port 18489] [--https-port 443]" >&2
    return 2
  fi
  local action="$1"
  shift
  local port="$DEFAULT_PORT" https_port="443"
  while [ $# -gt 0 ]; do
    case "$1" in
      --port) require_opt_val "$1" $#; port="$2"; shift 2 ;;
      --https-port) require_opt_val "$1" $#; https_port="$2"; shift 2 ;;
      *) echo "ERROR: unknown tailscale-serve option '$1'" >&2; return 2 ;;
    esac
  done
  validate_port "$port"
  validate_port "$https_port"

  local ts_bin
  ts_bin="$(find_tailscale || true)"
  if [ -z "$ts_bin" ]; then
    echo "ERROR: tailscale CLI not found." >&2
    return 1
  fi

  case "$action" in
    on)
      # Strictly tailnet-only `tailscale serve` (NEVER `tailscale funnel`).
      "$ts_bin" serve --bg --https="$https_port" "http://127.0.0.1:${port}"
      ;;
    off)
      "$ts_bin" serve --https="$https_port" off
      ;;
    status)
      "$ts_bin" serve status
      ;;
    *)
      echo "ERROR: invalid tailscale-serve action '$action' (expected on, off, or status)." >&2
      return 2
      ;;
  esac
}

main() {
  if [ $# -lt 1 ]; then
    usage
    return 0
  fi
  reject_funnel_args "$@"
  local cmd="$1"
  shift
  case "$cmd" in
    -h|--help|help) usage ;;
    build) cmd_build "$@" ;;
    render-plist) cmd_render_plist "$@" ;;
    start) cmd_start "$@" ;;
    stop) cmd_stop "$@" ;;
    status) cmd_status "$@" ;;
    tailscale-serve) cmd_tailscale_serve "$@" ;;
    *)
      echo "ERROR: unknown command '$cmd'." >&2
      usage
      return 2
      ;;
  esac
}

main "$@"
