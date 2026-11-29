#!/usr/bin/env bash
# systemd-era guard for the sandbox relay-sync (CF-relay variant).
# Runs from a systemd timer (OS level, no agent platform involved) and
# does only two things:
#   1. If the proxy credentials in state/proxy.env differ from the ones
#      the running service process holds, restart the service so it
#      picks up the fresh credentials (the sandbox egress proxy rotates
#      credentials roughly every 12 minutes; a process holding stale
#      ones fails every request instantly). proxy.env itself is kept
#      fresh by the platform watchdog hook script, which runs with a
#      current environment; this guard only consumes the file.
#   2. If the service is down, start it; if its local heartbeat is
#      stale > 180s while the process lives (wedged), restart it.
# Silent in the journal unless it acts.
set -u
BRIDGE_HOME="${FEISHU_BRIDGE_HOME:-$HOME/workspace/feishu-bridge}"
UNIT="feishu-relay-sync-${FEISHU_BRIDGE_SLUG:-<SLUG>}.service"
PROXY_ENV="$BRIDGE_HOME/state/proxy.env"
HBFILE="$BRIDGE_HOME/state/relay_heartbeat_sandbox.json"

log() { echo "systemd-guard: $*"; }

# 1. Service down -> start.
if ! systemctl is-active --quiet "$UNIT"; then
  systemctl start "$UNIT" 2>/dev/null && log "service was down, started"
  exit 0
fi

MAINPID="$(systemctl show -p MainPID --value "$UNIT" 2>/dev/null || echo 0)"
if [[ -z "$MAINPID" || "$MAINPID" == "0" ]]; then
  exit 0
fi

# 2. Proxy credential drift -> restart to pick up proxy.env.
if [[ -f "$PROXY_ENV" ]]; then
  file_hash="$(grep -E '^https_proxy=' "$PROXY_ENV" 2>/dev/null | head -1 | sha256sum | cut -c1-16)"
  proc_hash="$(tr '\0' '\n' < "/proc/$MAINPID/environ" 2>/dev/null | grep -E '^https_proxy=' | head -1 | sha256sum | cut -c1-16)"
  if [[ -n "$file_hash" && -n "$proc_hash" && "$file_hash" != "$proc_hash" ]]; then
    systemctl restart "$UNIT" && log "proxy credentials rotated, service restarted pid=$MAINPID"
    exit 0
  fi
fi

# 3. Wedged (alive but heartbeat stale) -> restart.
hb_age="$(python3 - "$HBFILE" <<'PY'
import json, sys, time
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        hb = json.load(f)
    print(int(time.time()) - int(hb.get("ts") or 0))
except Exception:
    print(999999)
PY
)"
if [[ "${hb_age:-0}" -gt 180 ]]; then
  systemctl restart "$UNIT" && log "heartbeat stale ${hb_age}s, service restarted pid=$MAINPID"
  exit 0
fi

exit 0
