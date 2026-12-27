#!/usr/bin/env bash
# Frappe socketio (9000) + single-port proxy (8080). No systemd/nginx needed. Idempotent.
set -uo pipefail
BENCH_DIR="${1:-$HOME/frappe/frappe-bench}"
SITE="${2:-site1.local}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$BENCH_DIR" || exit 1

# undo the earlier nginx/systemd layout if this machine still has it
if [ -e /etc/nginx/sites-enabled/erpnext-flow ]; then
  sudo -n rm -f /etc/nginx/sites-enabled/erpnext-flow
  sudo -n systemctl stop nginx >/dev/null 2>&1
  if [ -f /etc/systemd/system/erpnext.service.bak-8000 ]; then
    sudo -n cp /etc/systemd/system/erpnext.service.bak-8000 /etc/systemd/system/erpnext.service
    sudo -n systemctl daemon-reload
    sudo -n systemctl restart erpnext
  fi
fi
sudo -n systemctl disable --now erpnext-socketio >/dev/null 2>&1

RT=on
loud() { echo "!!!!!!!! FLOW REALTIME: $*" >&2; echo "::warning::FLOW REALTIME: $*"; }

bench set-config -g webserver_port 8000 >/dev/null
# socketio authenticates over loopback instead of going back out through the tunnel
bench set-config -g webserver_host 127.0.0.1 >/dev/null

# [s] keeps pkill from matching unrelated callers; the second pattern also ends the respawn loop
pkill -f 'node apps/frappe/[s]ocketio.js'
pkill -f 'logs/flow_[p]roxy.js'
sleep 1
mkdir -p logs
command -v node >/dev/null 2>&1 || { RT=off; loud "node not found"; }
[ -f apps/frappe/realtime/flow_handlers.js ] || { RT=off; loud "relay file missing"; }
WIRE="skip"
if [ "$RT" = on ]; then
  WIRE="$(python3 "$HERE/wire_handlers.py" 2>&1 | tail -2 | tr '\n' ' ')"
  case "$WIRE" in *REALTIME_WIRED*) WIRE="ok" ;; *) RT=off; loud "could not wire the relay: $WIRE" ;; esac
fi

if [ "$RT" = on ]; then
  bench set-config -g socketio_port 9000 >/dev/null
  setsid nohup node apps/frappe/socketio.js >logs/socketio.log 2>&1 </dev/null &
else
  bench set-config -g socketio_port 0 >/dev/null
fi

PROXY=off
if command -v node >/dev/null 2>&1 && cp "$HERE/flow_proxy.js" logs/flow_proxy.js; then
  SITE="$SITE" setsid nohup bash -c 'while :; do node logs/flow_proxy.js; sleep 2; done' >logs/flow_proxy.log 2>&1 </dev/null &
  for _ in $(seq 1 30); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 http://127.0.0.1:8080/api/method/ping)" = 200 ] && { PROXY=on; break; }
    sleep 1
  done
fi

S=000
if [ "$RT" = on ] && [ "$PROXY" = on ]; then
  for _ in $(seq 1 30); do
    S=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 'http://127.0.0.1:8080/socket.io/?EIO=4&transport=polling')
    [ "$S" = 200 ] && break
    sleep 1
  done
fi
echo "REALTIME=$RT PROXY=$PROXY SOCKET_VIA_PROXY=$S RELAY_FILE=$([ -f apps/frappe/realtime/flow_handlers.js ] && echo yes || echo no) NODE=$(command -v node || echo none) WIRE=$WIRE SOCKET_9000=$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 'http://127.0.0.1:9000/socket.io/?EIO=4&transport=polling')"
echo "::notice::REALTIME=$RT RELAY_FILE=$([ -f apps/frappe/realtime/flow_handlers.js ] && echo yes || echo no) NODE=$(command -v node || echo none) WIRE=$WIRE SOCKET_9000=$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 'http://127.0.0.1:9000/socket.io/?EIO=4&transport=polling')"
[ "$PROXY" = on ] || loud "proxy is down, serve the site on 8000"
[ "$S" = 200 ] || { loud "live replies are OFF"; tail -20 logs/socketio.log logs/flow_proxy.log 2>/dev/null; exit 1; }
