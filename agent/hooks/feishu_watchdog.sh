#!/usr/bin/env bash
# Sandbox relay-sync watchdog hook (CF-relay variant), systemd era.
#
# The sandbox relay-sync is supervised by systemd
# (feishu-relay-sync-<SLUG>.service + a 2-minute guard timer that
# restarts it on proxy-credential drift or a stale heartbeat — see
# agent/systemd/ and agent/systemd-guard.sh). Process survival does
# NOT depend on this hook. The hook keeps exactly two script-level
# duties, both silent while healthy (zero token):
#
#   1. Refresh state/proxy.env from THIS process's environment when
#      the egress-proxy credentials have rotated. Hook runs get a
#      fresh platform environment; systemd consumes the file. (If hook
#      scheduling itself stalls, proxy.env goes stale and the
#      server-side probe alerts the user via Feishu; when hooks
#      resume, everything self-heals without an agent.)
#   2. If a VM replacement wiped /etc and the systemd units are gone,
#      reinstall them from the bridge home (agent/install-systemd.sh)
#      and wake so an agent can verify the recovery.
#
# The worker prompt for the wake cases lives in hooks/prompts.md.
#
# Paths: $FEISHU_BRIDGE_HOME (default ~/workspace/feishu-bridge),
# slug: $FEISHU_BRIDGE_SLUG.
set -euo pipefail
source "$HATCH_HOOK_RUNTIME"

BRIDGE_HOME="${FEISHU_BRIDGE_HOME:-$HOME/workspace/feishu-bridge}"
SLUG="${FEISHU_BRIDGE_SLUG:-<SLUG>}"
PROXY_ENV="$BRIDGE_HOME/state/proxy.env"
UNIT_FILE="/etc/systemd/system/feishu-relay-sync-$SLUG.service"
INSTALLER="$BRIDGE_HOME/agent/install-systemd.sh"

# Duty 1: refresh proxy.env on credential rotation.
if [[ -n "${https_proxy:-}" ]]; then
  cur_hash="$(printf '%s' "$https_proxy" | sha256sum | cut -c1-16)"
  file_hash=""
  if [[ -f "$PROXY_ENV" ]]; then
    file_hash="$(grep -E '^https_proxy=' "$PROXY_ENV" 2>/dev/null | head -1 | cut -d= -f2- | sha256sum | cut -c1-16)"
  fi
  if [[ "$cur_hash" != "$file_hash" ]]; then
    tmp="$PROXY_ENV.tmp"
    env | grep -iE '^(http_proxy|https_proxy|all_proxy|no_proxy)=' > "$tmp" || true
    chmod 600 "$tmp"
    mv "$tmp" "$PROXY_ENV"
    log "proxy_env_refreshed" "{}"
  fi
fi

# Duty 2: units wiped by a VM replacement -> reinstall.
if [[ ! -f "$UNIT_FILE" ]]; then
  if [[ -x "$INSTALLER" ]] && FEISHU_BRIDGE_HOME="$BRIDGE_HOME" FEISHU_BRIDGE_SLUG="$SLUG" "$INSTALLER" >/dev/null 2>&1; then
    sleep 3
    if systemctl is-active --quiet "feishu-relay-sync-$SLUG.service"; then
      payload='{"reason":"systemd_units_reinstalled"}'
      log "systemd_units_reinstalled" "$payload"
      wake "feishu bridge systemd units were missing (VM replacement?) and have been reinstalled" "$payload"
      exit 0
    fi
  fi
  payload='{"reason":"systemd_units_missing_unrecoverable"}'
  log "systemd_units_missing" "$payload"
  wake "feishu bridge systemd units are missing and reinstall failed" "$payload"
  exit 0
fi

silent "systemd era: proxy.env fresh, units present" "{}"
