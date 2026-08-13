# Stop only the product OpenCode backend on 127.0.0.1:4010. Never touches 4011.
$ErrorActionPreference = "Stop"
$ProductDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot = (Resolve-Path (Join-Path $ProductDir "..")).Path
$PidFile = Join-Path $ProductDir ".pid"
$TargetPort = 4010

function Get-LoopbackListener([int]$Port) {
  Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
    Where-Object { $_.LocalAddress -eq "127.0.0.1" -or $_.LocalAddress -eq "::1" }
}

function Get-Cmd([int]$ProcId) {
  $p = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcId" -ErrorAction SilentlyContinue
  if ($p) { return [string]$p.CommandLine }
  return ""
}

function Get-IdentityText([int]$ProcId) {
  $parts = New-Object System.Collections.Generic.List[string]
  $cur = $ProcId
  $guard = 0
  while ($cur -gt 0 -and $guard -lt 8) {
    $p = Get-CimInstance Win32_Process -Filter "ProcessId=$cur" -ErrorAction SilentlyContinue
    if (-not $p) { break }
    $name = [string]$p.Name
    if ($name -match "grok|explorer|services|svchost|WmiPrvSE|WmiApSrv") { break }
    $parts.Add([string]$p.CommandLine)
    $cur = [int]$p.ParentProcessId
    $guard++
  }
  return ($parts -join " | ")
}

function Test-OpenCodeBackend([int]$ProcId) {
  $cmd = Get-Cmd $ProcId
  if ([string]::IsNullOrWhiteSpace($cmd)) { return $false }
  if ($cmd -notmatch "bun") { return $false }
  if ($cmd -notmatch "packages[/\\]opencode") { return $false }
  if ($cmd -notmatch "serve") { return $false }
  if ($cmd -notmatch "4010") { return $false }
  $text = (Get-IdentityText $ProcId).Replace("/", "\")
  if ($text -notlike "*\OPEN CODE VERSIONS\opencode-core*") { return $false }
  return $true
}

function Read-PidFile {
  if (-not (Test-Path $PidFile)) { return $null }
  $map = @{}
  foreach ($line in Get-Content $PidFile) {
    if ($line -match "^([^=]+)=(.*)$") { $map[$Matches[1]] = $Matches[2] }
  }
  return $map
}

function Resolve-Target {
  $record = Read-PidFile
  if ($record -and $record.pid) {
    $candidate = 0
    [void][int]::TryParse($record.pid, [ref]$candidate)
    if ($candidate -gt 0) {
      $alive = Get-CimInstance Win32_Process -Filter "ProcessId=$candidate" -ErrorAction SilentlyContinue
      $listen = @(Get-LoopbackListener -Port $TargetPort | Where-Object { $_.OwningProcess -eq $candidate })
      if ($alive -and $listen.Count -gt 0 -and (Test-OpenCodeBackend $candidate)) {
        return $candidate
      }
    }
  }
  $hit = @(Get-LoopbackListener -Port $TargetPort)
  if ($hit.Count -eq 0) { return $null }
  $owner = [int]$hit[0].OwningProcess
  if (Test-OpenCodeBackend $owner) { return $owner }
  $cmd = Get-Cmd $owner
  throw "BLOQUEADO: LISTENER AJENO O NO ATRIBUIBLE PID=$owner cmd=$($cmd.Substring(0, [Math]::Min(180, $cmd.Length)))"
}

try {
  $target = Resolve-Target
} catch {
  Write-Host $_.Exception.Message
  exit 2
}

if (-not $target) {
  if (Test-Path $PidFile) { Remove-Item $PidFile -Force }
  Write-Host "YA DETENIDO"
  exit 0
}

Stop-Process -Id $target -Force -ErrorAction SilentlyContinue

$deadline = (Get-Date).AddSeconds(15)
while ((Get-Date) -lt $deadline) {
  $left = @(Get-LoopbackListener -Port $TargetPort)
  if ($left.Count -eq 0) { break }
  Start-Sleep -Milliseconds 400
}

$still = @(Get-LoopbackListener -Port $TargetPort)
if ($still.Count -gt 0) {
  Write-Host "ERROR: PID DESFASADO / parada incompleta"
  Write-Host "Listener still on $TargetPort PID=$($still[0].OwningProcess)"
  exit 1
}

if (Test-Path $PidFile) { Remove-Item $PidFile -Force }
Write-Host "DETENIDO Y VERIFICADO"
Write-Host "Stopped OpenCode backend PID $target"
exit 0
