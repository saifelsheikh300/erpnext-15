#!/usr/bin/env bash
# CI harness (test-only, not part of the product).
# Runs inside Ubuntu on WSL2 on a GitHub-hosted Windows runner.
#   win10-11-wsl.sh <phase> <diag-dir> <tag> <raw-base>
#   phase: fetch | run1 | run2 | verify | scrub
set -uo pipefail

PHASE="${1:-}"
DIAG="${2:-}"
TAG="${3:-run}"
RAW="${4:-}"

mkdir -p "$DIAG" 2>/dev/null || true
LOG="$DIAG/$PHASE.log"
if [ -n "$DIAG" ]; then
  exec > >(tee -a "$LOG") 2>&1
fi

say() { echo; echo "##### $* #####"; }

say "HARNESS phase=$PHASE tag=$TAG $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "WHOAMI=$(id -un) UID=$(id -u) HOME=$HOME"
echo "PWD=$(pwd)"
echo "WSL_DISTRO_NAME=${WSL_DISTRO_NAME:-<unset>}"
echo "WSL_INTEROP=${WSL_INTEROP:-<unset>}"
echo "KERNEL=$(uname -r)"
. /etc/os-release 2>/dev/null && echo "OS=${PRETTY_NAME:-unknown}"
echo "PID1=$(ps -p 1 -o comm= 2>/dev/null)"
echo "MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null)"
echo "SWAP=$(free -m 2>/dev/null | awk '/Swap/{print $2"MB"}')"
echo "DISK_HOME=$(df -h "$HOME" 2>/dev/null | tail -1)"
if sudo -n true 2>/dev/null; then echo "SUDO_NOPASSWD=yes"; else echo "SUDO_NOPASSWD=no"; fi
echo "CURL=$(curl --version 2>/dev/null | head -1)"

case "$PHASE" in

fetch)
  say "download installer from $RAW/install-erpnext-wsl.sh"
  curl -fsSL "$RAW/install-erpnext-wsl.sh" -o "$HOME/install-erpnext-wsl.sh"
  echo "CURL_RC=$?"
  ls -l "$HOME/install-erpnext-wsl.sh" 2>&1
  sha256sum "$HOME/install-erpnext-wsl.sh" 2>&1
  ;;

run1|run2)
  say "RUN $PHASE start $(date -u '+%H:%M:%SZ')"
  echo "installer head:"
  head -5 "$HOME/install-erpnext-wsl.sh" 2>&1
  echo "---- installer output begins ----"
  bash "$HOME/install-erpnext-wsl.sh"
  rc=$?
  echo "---- installer output ends ----"
  echo "INSTALL_RC_${PHASE}=${rc}"
  echo "elapsed_marker $(date -u '+%H:%M:%SZ')"
  ;;

verify)
  say "systemd + services"
  echo "PID1=$(ps -p 1 -o comm= 2>/dev/null)"
  systemctl is-system-running 2>&1 || true
  for s in erpnext erpnext-redis erpnext-worker erpnext-scheduler mariadb redis-server; do
    printf '%s=%s\n' "$s" "$(systemctl is-active "$s" 2>&1 || true)"
  done
  say "systemctl status erpnext (tail)"
  systemctl status erpnext --no-pager -l 2>&1 | tail -25
  say "http from inside WSL"
  for p in / /login /app /api/method/ping; do
    code=$(curl -s -o /tmp/pg.html -w '%{http_code}' -L --max-time 30 "http://localhost:8000$p")
    title=$(grep -o -m1 '<title>[^<]*' /tmp/pg.html 2>/dev/null | sed 's/<title>//')
    echo "HTTP $p -> $code title=[$title]"
  done
  echo "ping_body=$(curl -s --max-time 20 http://localhost:8000/api/method/ping)"
  say "bench checks"
  if cd "$HOME/frappe/frappe-bench" 2>/dev/null; then
    echo "APPS=$(bench --site site1.local list-apps 2>&1 | tr '\n' ' ')"
    echo "SETUP_COMPLETE=$(bench --site site1.local execute frappe.db.get_single_value --args '["System Settings","setup_complete"]' 2>&1 | tail -1)"
    echo "COMPANIES=$(bench --site site1.local execute frappe.client.get_count --args '["Company"]' 2>&1 | tail -1)"
    echo "USERS=$(bench --site site1.local execute frappe.client.get_count --args '["User"]' 2>&1 | tail -1)"
    echo "SITE_CONFIG_HAS_DB=$(grep -c 'db_name' sites/site1.local/site_config.json 2>/dev/null)"
  else
    echo "NO_BENCH_DIR at $HOME/frappe/frappe-bench"
  fi
  say "processes and ports"
  ps -eo pid,comm,args 2>/dev/null | grep -Ei 'gunicorn|frappe|redis-server|mariadbd|mysqld' | grep -v grep | head -15
  (ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null) | head -15
  say "wsl startup file"
  ls -l /mnt/c/Users/*/AppData/Roaming/Microsoft/Windows/Start\ Menu/Programs/Startup/ 2>&1 | head -10
  ;;

scrub)
  for f in "$DIAG"/*.log; do
    [ -f "$f" ] || continue
    sed -i -E 's/(ADMINPASS|DBPASS|MARIADB_ROOT_PASSWORD|root password)([[:space:]]*[:=][[:space:]]*).*/\1\2***REDACTED***/I' "$f"
    sed -i -E 's/(الباسورد|باسورد MariaDB)([[:space:]]*:).*/\1\2 ***REDACTED***/' "$f"
    lines=$(wc -l <"$f")
    if [ "$lines" -gt 9000 ]; then
      { head -1500 "$f"; echo "... [truncated $((lines-7500)) lines] ..."; tail -6000 "$f"; } > "$f.cut" && mv "$f.cut" "$f"
    fi
    echo "$f lines=$lines size=$(du -h "$f" | cut -f1)"
  done
  ;;

*)
  echo "unknown phase: $PHASE"
  exit 2
  ;;
esac

echo "##### HARNESS phase=$PHASE done #####"
sleep 1
