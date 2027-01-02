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
  Log $out.TrimEnd()
  Log "[exit=$LASTEXITCODE]"
  return $out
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
if (($list -join " ") -notmatch [regex]::Escape($Distro)) {
  Cap "wsl --set-default-version 2" { wsl --set-default-version 2 }
  Cap "wsl --install -d $Distro --no-launch --web-download" { wsl --install -d $Distro --no-launch --web-download }
  Start-Sleep -Seconds 15
  Cap "wsl -l -v after install" { wsl -l -v }
}

Cap "distro identity" { wsl -d $Distro -u root -- bash -c 'cat /etc/os-release | head -2; echo PID1=$(ps -p 1 -o comm=); (id saif 2>/dev/null || echo NO_SAIF_USER)' }
Cap "create saif + passwordless sudo" { wsl -d $Distro -u root -- bash -c 'id saif >/dev/null 2>&1 || useradd -m -s /bin/bash saif; printf "saif ALL=(ALL) NOPASSWD:ALL\n" > /etc/sudoers.d/saif; chmod 440 /etc/sudoers.d/saif; id saif; sudo -u saif -H bash -c "sudo -n true && echo SUDO_NOPASSWD_OK"' }

$wslRoot = ((& wsl -d $Distro -u root -- wslpath -a "$root") | Out-String).Trim()
Log "WSL_ROOT=$wslRoot"
$wslDiag = "$wslRoot/.diag/win10-11"
$harness = "$wslRoot/win10-11-wsl.sh"
$raw = "https://raw.githubusercontent.com/saifelsheikh300/erpnext-15/$Ref"
Log "HARNESS=$harness"
Log "RAW=$raw"

function Phase([string]$p) {
  Log "=== PHASE $p (start $(Get-Date -Format o)) ==="
  $out = (& wsl -d $Distro -u saif -- bash $harness $p $wslDiag $Tag $raw 2>&1 | Out-String)
  Log $out.TrimEnd()
  Log "[exit=$LASTEXITCODE]"
  Log "=== PHASE $p (end $(Get-Date -Format o)) ==="
}

Phase "fetch"
Phase "run1"
Cap "wsl --shutdown (apply systemd=true)" { wsl --shutdown; Start-Sleep -Seconds 12; "shutdown done" }
Cap "systemd after restart" { wsl -d $Distro -u root -- bash -c 'echo PID1=$(ps -p 1 -o comm=); (systemctl is-system-running 2>&1 || true)' }
Phase "run2"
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
