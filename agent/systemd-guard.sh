#!/usr/bin/env bash
# systemd-era guard for the sandbox relay-sync (CF-relay variant).
# Runs from a systemd timer (OS level, no agent platform involved) and
# does only two things:
#   1. Restart the service once its proxy credentials are ~8 minutes
#      old, so the new process picks up the fresh proxy.env (the
#      sandbox egress proxy issues per-process credentials that expire
#      roughly 11-12 minutes after issuance; a process holding expired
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

# 2. Credential age -> prophylactic restart. Do NOT compare proxy.env
# against the running process's env: the sandbox issues DIFFERENT
# proxy credentials to every spawned process, so the two always
# differ and a drift check restart-loops the service every guard
# cycle (observed 2026-11-29, a start every ~130 s). Credentials are
# bearer tokens that stay valid roughly 11-12 min from issuance
# regardless of which process presents them, so restart on AGE: the
# new process picks up the latest proxy.env the hook wrote.
start_mono="$(systemctl show -p ExecMainStartTimestampMonotonic --value "$UNIT" 2>/dev/null || echo 0)"
now_mono="$(awk '{print int($1 * 1000000)}' /proc/uptime 2>/dev/null || echo 0)"
if [[ "${start_mono:-0}" -gt 0 && "${now_mono:-0}" -gt 0 ]]; then
  age_s=$(( (now_mono - start_mono) / 1000000 ))
  if [[ "$age_s" -gt 480 ]]; then
    systemctl restart "$UNIT" && log "credentials age ${age_s}s > 480s, service restarted pid=$MAINPID"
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
