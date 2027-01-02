<#
  CI harness (test-only, not part of the product).
  Real Windows run of the Windows 10/11 (WSL2) install path.
  Driven by .github/workflows/win10-11-test.yml.
#>
param(
  [string]$Tag = "run",
  [string]$Distro = "Ubuntu-24.04",
  [string]$Ref = "win10-11-test",
  [switch]$ProbeOnly
)

$ErrorActionPreference = "Continue"
try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch {}
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)

$root = (Get-Location).Path
$diag = Join-Path $root ".diag\win10-11"
New-Item -ItemType Directory -Force -Path $diag | Out-Null
$main = Join-Path $diag "$Tag.txt"
Set-Content -Path $main -Value "" -Encoding utf8

function Log([string]$s) {
  if ($null -eq $s) { $s = "" }
  Add-Content -Path $main -Value $s -Encoding utf8
  Write-Host $s
}

function Cap([string]$label, [scriptblock]$sb) {
  Log "--- $label ---"
  $out = ""
  try { $out = (& $sb 2>&1 | Out-String) } catch { $out = "EXCEPTION: $($_.Exception.Message)" }
  $out = ($out -replace "`0", "")
  Log $out.TrimEnd()
  Log "[exit=$LASTEXITCODE]"
  return $out
}

function ToWslPath([string]$p) {
  $p = $p -replace '\\', '/'
  if ($p -match '^([A-Za-z]):/(.*)$') { return ("/mnt/" + $matches[1].ToLower() + "/" + $matches[2]) }
  return $p
}

Log "== HOST =="
Log ((Get-CimInstance Win32_OperatingSystem | Select-Object Caption,Version,BuildNumber,OSArchitecture | Format-List | Out-String).TrimEnd())
Log ("RAM_GB=" + [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory/1GB,1))
Log ("C_FREE_GB=" + [math]::Round((Get-PSDrive C).Free/1GB,1))
if (Test-Path "D:\") { Log ("D_FREE_GB=" + [math]::Round((Get-PSDrive D).Free/1GB,1)) }
Log ("RUNNER_IMAGE=" + $env:ImageOS + " / " + $env:ImageVersion)
Log ("TAG=" + $Tag)

Cap "wsl --version" { wsl --version }
Cap "wsl --status" { wsl --status }
Cap "wsl -l -v" { wsl -l -v }

if ($ProbeOnly) {
  Cap "probe: wsl --install -d $Distro --no-launch --web-download" { wsl --install -d $Distro --no-launch --web-download }
  Cap "probe: wsl -l -v after install" { wsl -l -v }
  Log "PROBE_ONLY_DONE"
  exit 0
}

$list = Cap "wsl -l -q" { wsl -l -q }
if ($list -notmatch [regex]::Escape($Distro)) {
  Cap "wsl --set-default-version 2" { wsl --set-default-version 2 }
  Cap "wsl --install -d $Distro --no-launch --web-download" { wsl --install -d $Distro --no-launch --web-download }
  Start-Sleep -Seconds 15
  Cap "wsl -l -v after install" { wsl -l -v }
}

# --- disk: the distro VHD lands on C: which is small on this image; move it to D: ---
$moveTarget = "D:\wsl\$Distro"
if ((Test-Path "D:\") -and -not (Test-Path $moveTarget)) {
  Cap "wsl --shutdown before move" { wsl --shutdown; Start-Sleep -Seconds 5; "ok" }
  New-Item -ItemType Directory -Force -Path $moveTarget | Out-Null
  $mv = Cap "wsl --manage $Distro --move $moveTarget" { wsl --manage $Distro --move $moveTarget }
  if ($mv -match "error|failed|not supported|invalid") {
    Cap "fallback: export" { wsl --export $Distro "D:\wsl\$Distro.tar" }
    Cap "fallback: unregister" { wsl --unregister $Distro }
    Cap "fallback: import" { wsl --import $Distro $moveTarget "D:\wsl\$Distro.tar" --version 2 }
    Cap "fallback: set default" { wsl --set-default $Distro }
  }
  Cap "wsl -l -v after move" { wsl -l -v }
  Log ("C_FREE_GB_after_move=" + [math]::Round((Get-PSDrive C).Free/1GB,1))
  Log ("D_FREE_GB_after_move=" + [math]::Round((Get-PSDrive D).Free/1GB,1))
}

Cap "distro identity" { wsl -d $Distro -u root -- bash -c 'cat /etc/os-release | head -2; echo PID1=$(ps -p 1 -o comm=); (id saif 2>/dev/null || echo NO_SAIF_USER)' }
Cap "create saif + passwordless sudo" { wsl -d $Distro -u root -- bash -c 'id saif >/dev/null 2>&1 || useradd -m -s /bin/bash saif; printf "saif ALL=(ALL) NOPASSWD:ALL\n" > /etc/sudoers.d/saif; chmod 440 /etc/sudoers.d/saif; id saif; sudo -u saif -H bash -c "sudo -n true && echo SUDO_NOPASSWD_OK"' }

# --- the bash side of the harness is embedded here so one file changes per iteration ---
$bashPath = Join-Path $root "win10-11-wsl.sh"
$bashText = @'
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
status() { # $1 phase  $2 rc
  if [ -n "${DIAG:-}" ] && [ -d "${DIAG:-}" ]; then printf '%s=%s\n' "$1" "$2" >> "$DIAG/status.txt"; fi
}

say "HARNESS phase=$PHASE tag=$TAG $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "WHOAMI=$(id -un) UID=$(id -u) HOME=$HOME"
echo "PWD=$(pwd)"
echo "WSL_DISTRO_NAME=${WSL_DISTRO_NAME:-<unset>}"
echo "WSL_INTEROP=${WSL_INTEROP:-<unset>}"
echo "KERNEL=$(uname -r)"
. /etc/os-release 2>/dev/null && echo "OS=${PRETTY_NAME:-unknown}"
echo "PID1=$(ps -p 1 -o comm= 2>/dev/null)"
echo "NPROC=$(nproc 2>/dev/null)"
echo "MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null)"
echo "SWAP=$(free -m 2>/dev/null | awk '/Swap/{print $2"MB"}')"
echo "DISK_HOME=$(df -h "$HOME" 2>/dev/null | tail -1)"
if sudo -n true 2>/dev/null; then echo "SUDO_NOPASSWD=yes"; else echo "SUDO_NOPASSWD=no"; fi
echo "CURL=$(curl --version 2>/dev/null | head -1)"

case "$PHASE" in

fetch)
  say "download installer from $RAW/install-erpnext-wsl.sh"
  curl -fsSL "$RAW/install-erpnext-wsl.sh" -o "$HOME/install-erpnext-wsl.sh"
  _rc=$?
  echo "CURL_RC=$_rc"
  status fetch "$_rc"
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
  status "$PHASE" "$rc"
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
  echo "frappe_ping=$(curl -s --max-time 20 http://localhost:8000/api/method/frappe.ping)"
  echo "disk_after=$(df -h "$HOME" | tail -1)"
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
  say "installer side logs"
  for f in /tmp/finstall.txt /tmp/flow_harness.log /tmp/flow_deps.log /tmp/backuppage.log /tmp/flowdiag.txt /tmp/rapp_build.log /tmp/flow_migrate.log /tmp/flow_node.log /tmp/cycle_report.txt; do
    echo "--- $f ---"
    if [ -f "$f" ]; then tail -60 "$f"; else echo "(missing)"; fi
  done
  echo "--- bench .diag/flowdiag.txt ---"
  tail -60 "$HOME/frappe/frappe-bench/.diag/flowdiag.txt" 2>/dev/null || echo "(missing)"
  echo "--- frappe harness source dir ---"
  for d in $(find "$HOME/src" -maxdepth 6 -type d -name harness 2>/dev/null | head -3); do echo "$d:"; ls -l "$d" | head -10; done
  echo "--- flow_harness in site-packages ---"
  ls -d "$HOME"/frappe/frappe-bench/env/lib/python3*/site-packages/flow_harness 2>/dev/null || echo "(missing)"
  say "flow panel + unit list"
  echo "flow_http=$(curl -s -o /tmp/flowpg.html -w '%{http_code}' -L --max-time 30 http://localhost:8000/flow)"
  echo "flow_title=$(grep -o -m1 '<title>[^<]*' /tmp/flowpg.html 2>/dev/null | sed 's/<title>//')"
  echo "flow_cli=$(cd "$HOME/frappe/frappe-bench" && env/bin/flow --version 2>&1 | tail -1)"
  systemctl list-unit-files --no-pager >/tmp/units.txt 2>&1; echo "list_unit_files_rc=$?"
  echo "erpnext_units=$(grep -c '^erpnext' /tmp/units.txt)"
  grep '^erpnext' /tmp/units.txt | head -5
  grep -c 'HARNESS_NODE' /tmp/flow_node.log 2>/dev/null || true
  tail -2 /tmp/flow_node.log 2>/dev/null

  say "doctor.sh self-check (re-run)"
  DOC="$HOME/src/erpnext-15-main/customizations/doctor.sh"
  if [ -f "$DOC" ]; then
    ERP_DOCTOR_REPORT=/tmp/docrep.txt DOCTOR_STARTUP_WAIT=5 DOCTOR_POLL=3 bash "$DOC" --site site1.local --bench "$HOME/frappe/frappe-bench" --port 8000 >/tmp/docout.txt 2>&1
    echo "DOCTOR_RC=$?"
    echo "--- doctor report ---"
    head -40 /tmp/docrep.txt 2>/dev/null || echo "(no report)"
    echo "--- doctor output tail ---"
    tail -25 /tmp/docout.txt 2>/dev/null
  else
    echo "doctor.sh not found at $DOC"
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
'@
$bashText = ($bashText -replace "`r`n", "`n")
[IO.File]::WriteAllText($bashPath, $bashText + "`n", (New-Object System.Text.UTF8Encoding($false)))
Log ("WROTE_HARNESS=" + $bashPath + " bytes=" + (Get-Item $bashPath).Length)

$wslRoot = ToWslPath $root
Cap "wslpath cross-check" { wsl -d $Distro -u root -- wslpath -a "$root" }
Log "WSL_ROOT=$wslRoot"
$wslDiag = "$wslRoot/.diag/win10-11"
$harness = "$wslRoot/win10-11-wsl.sh"
$raw = "https://raw.githubusercontent.com/saifelsheikh300/erpnext-15/$Ref"
Log "HARNESS=$harness"
Log "RAW=$raw"
Cap "harness exists" { wsl -d $Distro -u root -- bash -c "ls -l $harness; ls -d $wslDiag" }

function Phase([string]$p) {
  Log "=== PHASE $p (start $(Get-Date -Format o)) ==="
  $out = (& wsl -d $Distro -u saif -- bash $harness $p $wslDiag $Tag $raw 2>&1 | Out-String)
  $out = ($out -replace "`0", "")
  Log $out.TrimEnd()
  Log "[exit=$LASTEXITCODE]"
  Log "=== PHASE $p (end $(Get-Date -Format o)) ==="
}

Phase "fetch"
Phase "run1"
$status = ""
try { $status = (Cap "status so far" { wsl -d $Distro -u root -- bash -c "cat $wslDiag/status.txt 2>/dev/null || echo none" }) } catch {}
Log "STATUS=$status"
if ($status -notmatch "run1=0") {
  Log "run1 did not report success - restarting the distro and running again (resume path)"
  Cap "wsl --shutdown" { wsl --shutdown; Start-Sleep -Seconds 12; "shutdown done" }
  Cap "systemd after restart" { wsl -d $Distro -u root -- bash -c 'echo PID1=$(ps -p 1 -o comm=); (systemctl is-system-running 2>&1 || true)' }
  Phase "run2"
}
Phase "verify"
Cap "http from the Windows host (localhost forwarding)" {
  foreach ($p in @("/login","/api/method/ping","/app")) {
    try {
      $r = Invoke-WebRequest -Uri "http://localhost:8000$p" -UseBasicParsing -TimeoutSec 40 -MaximumRedirection 5
      "HTTP $p -> $($r.StatusCode) bytes=$($r.Content.Length)"
      $t = [regex]::Match($r.Content,'<title>([^<]*)')
      if ($t.Success) { "title=" + $t.Groups[1].Value }
      if ($p -eq "/api/method/ping") { "body=" + ($r.Content -replace '\s+',' ') }
    } catch { "HTTP $p FAILED: $($_.Exception.Message)" }
  }
}
Phase "scrub"
Log "== END $(Get-Date -Format o) =="
exit 0
