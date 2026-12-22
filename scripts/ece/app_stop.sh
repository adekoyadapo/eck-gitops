#!/usr/bin/env bash
# Stop the local search-demo app (pass --clean to also remove stats/mode files).
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

clean_stats=0
if [ "${1:-}" = "--clean" ] || [ "${CLEAN_STATS:-0}" = "1" ]; then
  clean_stats=1
fi

stop_pid_file() {
  local pfile="$1" pid=""
  if [ ! -f "$pfile" ]; then
    return 0
  fi
  pid=$(tr -d '[:space:]' < "$pfile" 2>/dev/null || true)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    local cmd=""
    cmd=$(ps -p "$pid" -o command= 2>/dev/null || true)
    case "$cmd" in
      *search_demo*|*traffic.py*)
        kill "$pid" 2>/dev/null || true
        for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
          if ! kill -0 "$pid" 2>/dev/null; then
            break
          fi
          sleep 0.2
        done
        if kill -0 "$pid" 2>/dev/null; then
          kill -9 "$pid" 2>/dev/null || true
        fi
        ;;
    esac
  fi
  rm -f "$pfile"
}

log "Stopping search-demo app..."
if [ -f "$ECE_GEN_DIR/traffic.pid" ]; then
  echo "stop" > "$ECE_GEN_DIR/traffic.mode"
  stop_pid_file "$ECE_GEN_DIR/traffic.pid"
fi
stop_pid_file "$ECE_APP_PID_FILE"

if [ "$clean_stats" -eq 1 ]; then
  rm -f "$ECE_GEN_DIR/traffic.stats" "$ECE_GEN_DIR/traffic.stats.tmp" "$ECE_GEN_DIR/traffic.mode"
fi

ok "search-demo app stopped."
