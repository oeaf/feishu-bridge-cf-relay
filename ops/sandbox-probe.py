#!/usr/bin/env python3
"""Server-side probe for the SANDBOX side of one bridge (hook-independent).

Why this exists: the sandbox relay-sync is kept alive by agent-platform
hooks (prophylactic restart every ~10 min against egress-proxy credential
rotation). If the platform's hook scheduling itself stalls, a wedged
sandbox process can sit dead for hours while the server side keeps
queueing messages -- nothing is lost, but replies stop and nobody
notices. This probe runs on the SERVER under a systemd timer (no agent
platform involved), reads the sandbox heartbeat that relay-sync uploads
to the relay Worker (PUT /hbfile/<slug>-sandbox, throttled to 480s), and
drops an alert into the server's own queue/outbox when the heartbeat is
older than the threshold. The bridge daemon sends that file to the
owner's Feishu chat like any other outbox message, so the alert path
never touches the sandbox.

Behaviour:
  - stale & not yet alerted -> one alert message, state saved
  - still stale             -> nothing (one alert per outage episode)
  - fresh again & alerted   -> state cleared, log only (owner rule: recovery is never messaged)
  - Worker unreachable      -> log only, no alert (cannot distinguish a
                               Worker outage from a sandbox outage)

Config:
  --config        relay.json (same file relay-sync uses: relay_url,
                  relay_token or relay_token_file, slug, home_dir)
  --probe-config  probe.json: {"chat_id": "<owner p2p chat_id>",
                  "threshold_seconds": 900}
Env overrides (testing): PROBE_THRESHOLD=<seconds>, PROBE_TEXT_PREFIX=<s>

Stdlib only. Sends a browser User-Agent (Cloudflare blocks the default
Python UA with error 1010).
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36"


def log(home: Path, msg: str) -> None:
    line = f"{time.strftime('%Y-%m-%dT%H:%M:%S')} sandbox-probe {msg}"
    print(line, flush=True)
    try:
        logs = home / "logs"
        logs.mkdir(parents=True, exist_ok=True)
        with (logs / "probe.log").open("a", encoding="utf-8") as f:
            f.write(line + "\n")
    except Exception:
        pass


def load_relay_config(path: Path) -> dict:
    cfg = json.loads(path.read_text(encoding="utf-8"))
    token = cfg.get("relay_token") or ""
    if not token and cfg.get("relay_token_file"):
        token = Path(str(cfg["relay_token_file"])).expanduser().read_text(
            encoding="utf-8").strip()
    if not token:
        raise SystemExit("probe: relay token missing in config")
    cfg["_token"] = token
    cfg["_home"] = Path(str(cfg.get("home_dir") or ".")).expanduser()
    return cfg


def fetch_sandbox_heartbeat(cfg: dict) -> tuple[str, int | None]:
    """Return (status, ts): status is 'ok', 'missing' (404) or 'error'."""
    url = f"{cfg['relay_url'].rstrip('/')}/hb/{cfg['slug']}-sandbox"
    req = urllib.request.Request(
        url, headers={"Authorization": f"Bearer {cfg['_token']}",
                      "User-Agent": UA})
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        ts = int(data.get("ts") or 0)
        return ("ok", ts) if ts > 0 else ("error", None)
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return ("missing", None)
        return ("error", None)
    except Exception:
        return ("error", None)


def enqueue_alert(home: Path, chat_id: str, text: str) -> None:
    outbox = home / "queue" / "outbox"
    outbox.mkdir(parents=True, exist_ok=True)
    name = f"probe-alert-{int(time.time())}.json"
    tmp = outbox / (name + ".tmp")
    tmp.write_text(json.dumps({"chat_id": chat_id, "text": text},
                              ensure_ascii=False), encoding="utf-8")
    tmp.replace(outbox / name)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", required=True)
    ap.add_argument("--probe-config", required=True)
    args = ap.parse_args()

    cfg = load_relay_config(Path(args.config))
    home: Path = cfg["_home"]
    probe_cfg = json.loads(Path(args.probe_config).read_text(encoding="utf-8"))
    chat_id = str(probe_cfg.get("chat_id") or "")
    if not chat_id:
        raise SystemExit("probe: chat_id missing in probe config")
    threshold = int(os.environ.get("PROBE_THRESHOLD")
                    or probe_cfg.get("threshold_seconds") or 600)
    prefix = os.environ.get("PROBE_TEXT_PREFIX") or ""

    state_path = home / "state" / "probe_state.json"
    try:
        state = json.loads(state_path.read_text(encoding="utf-8"))
    except Exception:
        state = {}
    alerted = bool(state.get("alerted"))

    status, ts = fetch_sandbox_heartbeat(cfg)
    now = int(time.time())
    if status == "error":
        log(home, "heartbeat fetch failed (worker unreachable?); no alert")
        return 0
    age = None if ts is None else now - ts
    stale = age is None or age > threshold

    if stale and not alerted:
        if age is None:
            detail = "读不到沙箱心跳（从未上报或已被清除）"
        else:
            detail = f"沙箱心跳已停 {age // 60} 分钟（阈值 {threshold // 60} 分钟）"
        enqueue_alert(home, chat_id,
                      f"{prefix}⚠️ 飞书桥兜底告警：{detail}。"
                      "沙箱侧同步可能已停摆，消息不会丢（服务器侧照常排队），"
                      "但回复会延迟到沙箱恢复为止。")
        state = {"alerted": True, "since": now}
        state_path.parent.mkdir(parents=True, exist_ok=True)
        state_path.write_text(json.dumps(state), encoding="utf-8")
        log(home, f"ALERT sent stale age={age}")
    elif not stale and alerted:
        # Recovery is NEVER messaged to the owner (his standing rule:
        # no watchdog/recovery notifications). Log only, clear state.
        state = {"alerted": False}
        state_path.parent.mkdir(parents=True, exist_ok=True)
        state_path.write_text(json.dumps(state), encoding="utf-8")
        log(home, f"recovered (no message sent) age={age}")
    else:
        log(home, f"ok stale={stale} alerted={alerted} age={age}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
