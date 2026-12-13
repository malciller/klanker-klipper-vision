#!/bin/bash
set -u
STATE=/var/lib/go2rtc-watchdog
mkdir -p "$STATE"
read -r cons bytes < <(python3 - <<'PY'
import json, urllib.request
try:
    d = json.load(urllib.request.urlopen('http://127.0.0.1:1984/api/streams', timeout=3)).get('printer') or {}
except Exception:
    print('0 0'); raise SystemExit
print(len(d.get('consumers') or []), sum(int(p.get('bytes_recv') or 0) for p in (d.get('producers') or [])))
PY
)
if [ "${cons:-0}" -le 0 ]; then
  rm -f "$STATE/last" "$STATE/stall"
  exit 0
fi
last=$(cat "$STATE/last" 2>/dev/null || echo "")
if [ -n "$last" ] && [ "$bytes" -le "$last" ]; then
  stall=$(($(cat "$STATE/stall" 2>/dev/null || echo 0) + 1))
  echo "$stall" > "$STATE/stall"
  if [ "$stall" -ge 2 ]; then
    logger -t go2rtc-watchdog "stream stalled for ~60s; restarting go2rtc"
    systemctl restart go2rtc
    rm -f "$STATE/stall" "$STATE/last"
    exit 0
  fi
else
  rm -f "$STATE/stall"
fi
echo "$bytes" > "$STATE/last"
