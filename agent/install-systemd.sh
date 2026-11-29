#!/usr/bin/env bash
# Install (or restore) the sandbox-side systemd units for this bridge.
# Idempotent. Needed after a VM replacement wipes /etc: the platform
# watchdog hook calls this when it finds the units missing; a human or
# agent can also run it by hand. Unit sources live in agent/systemd/
# inside the bridge home (persistent), never only in /etc.
set -eu
BRIDGE_HOME="${FEISHU_BRIDGE_HOME:-$HOME/workspace/feishu-bridge}"
SLUG="${FEISHU_BRIDGE_SLUG:-<SLUG>}"
SRC="$BRIDGE_HOME/agent/systemd"
DST="/etc/systemd/system"

install -m 644 "$SRC/feishu-relay-sync-<slug>.service" "$DST/feishu-relay-sync-$SLUG.service"
install -m 644 "$SRC/feishu-relay-sync-guard-<slug>.service" "$DST/feishu-relay-sync-guard-$SLUG.service"
install -m 644 "$SRC/feishu-relay-sync-guard-<slug>.timer" "$DST/feishu-relay-sync-guard-$SLUG.timer"
chmod +x "$BRIDGE_HOME/agent/systemd-guard.sh"
systemctl daemon-reload
systemctl enable --now "feishu-relay-sync-$SLUG.service"
systemctl enable --now "feishu-relay-sync-guard-$SLUG.timer"
echo "systemd units installed and started for feishu-relay-sync-$SLUG"
