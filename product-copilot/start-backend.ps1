# Isolated OpenCode backend on loopback port 4010. Never touches port 4011.
# Runtime helper (untracked): product-copilot/.runtime-launch.ps1
$ErrorActionPreference = "Stop"
$ProductDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot = (Resolve-Path (Join-Path $ProductDir "..")).Path
$PasswordFile = Join-Path $ProductDir ".local-password"
$PidFile = Join-Path $ProductDir ".pid"
$WrapperFile = Join-Path $ProductDir ".runtime-launch.ps1"
$Bun = Join-Path $env:USERPROFILE ".bun\bin\bun.exe"
$TargetPort = 4010
$ProductName = "opencode-backend"
$WaitSeconds = 30
$LoopbackV4 = "127.0.0.1"
$ProductMarker = "\OPEN CODE VERSIONS\opencode-core"

function Get-LoopbackListener([int]$Port) {
  Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
    Where-Object { $_.LocalAddress -eq $LoopbackV4 }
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
  if ($text -notlike "*$ProductMarker*") { return $false }
  return $true
}

function Write-PidRecord([int]$ProcId) {
  $cmd = Get-Cmd $ProcId
  $hash = if ($cmd) {
    ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($cmd)))).Replace("-", "").Substring(0, 16)
  } else { "none" }
  $body = @(
    "pid=$ProcId"
    "port=$TargetPort"
    "product=$ProductName"
    "root=$RepoRoot"
    "started=$((Get-Date).ToString('o'))"
    "cmdhash=$hash"
  ) -join "`n"
  $tmp = "$PidFile.tmp"
  Set-Content -Path $tmp -Value $body -Encoding ascii
  Move-Item -LiteralPath $tmp -Destination $PidFile -Force
}

function Clear-StalePid {
  if (Test-Path $PidFile) { Remove-Item $PidFile -Force -ErrorAction SilentlyContinue }
}

if (-not (Test-Path $Bun)) {
  Write-Host "ERROR: PROCESO NO INICIO / TIMEOUT"
  Write-Host "bun.exe not found"
  exit 1
}

$existing = @(Get-LoopbackListener -Port $TargetPort)
if ($existing.Count -gt 0) {
  $owner = [int]$existing[0].OwningProcess
  if (Test-OpenCodeBackend $owner) {
    Write-PidRecord $owner
    Write-Host "YA ACTIVO"
    Write-Host ("PID " + $owner + " " + $LoopbackV4 + ":" + $TargetPort)
    exit 0
  }
  $cmd = Get-Cmd $owner
  Write-Host "BLOQUEADO: LISTENER AJENO O NO ATRIBUIBLE"
  Write-Host ("PID " + $owner + " cmd=" + $cmd.Substring(0, [Math]::Min(180, $cmd.Length)))
  exit 2
}

if (-not (Test-Path $PasswordFile)) {
  $bytes = New-Object byte[] 24
  [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  Set-Content -Path $PasswordFile -Value ([Convert]::ToBase64String($bytes)) -Encoding ascii -NoNewline
}

$forbidden = @(
  "GOOGLE_API_KEY", "GOOGLE_GENERATIVE_AI_API_KEY", "GEMINI_API_KEY",
  "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "XAI_API_KEY", "GROK_API_KEY",
  "OPENROUTER_API_KEY", "OLLAMA_HOST", "OLLAMA_API_KEY", "OPENCODE_AUTH_CONTENT"
)
$clearLines = $forbidden | ForEach-Object { "Remove-Item Env:$_ -ErrorAction SilentlyContinue" }
$pkgDir = Join-Path $RepoRoot "packages\opencode"
$wrapper = @(
  "`$ErrorActionPreference = 'Stop'"
  $clearLines
  "`$env:OPENCODE_SERVER_PASSWORD = (Get-Content -LiteralPath '$PasswordFile' -Raw).Trim()"
  "`$env:OPENCODE_SERVER_USERNAME = 'opencode'"
  "`$env:OPENCODE_CLIENT = 'product-openhands'"
  "Set-Location -LiteralPath '$RepoRoot'"
  "& '$Bun' --cwd '$pkgDir' src/index.ts serve --port 4010 --hostname $LoopbackV4"
) -join "`r`n"
Set-Content -LiteralPath $WrapperFile -Value $wrapper -Encoding ascii

$psExe = Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe"
$cmdLine = '"' + $psExe + '" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $WrapperFile + '"'
$startup = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
$created = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
  CommandLine = $cmdLine
  CurrentDirectory = $RepoRoot
  ProcessStartupInformation = $startup
}
if (-not $created -or $created.ReturnValue -ne 0) {
  Write-Host "ERROR: PROCESO NO INICIO / TIMEOUT"
  Write-Host ("Win32_Process.Create rc=" + $(if ($created) { $created.ReturnValue } else { "null" }))
  Clear-StalePid
  exit 1
}

$deadline = (Get-Date).AddSeconds($WaitSeconds)
$listenerPid = $null
while ((Get-Date) -lt $deadline) {
  Start-Sleep -Seconds 1
  $hit = @(Get-LoopbackListener -Port $TargetPort)
  if ($hit.Count -gt 0) {
    $candidate = [int]$hit[0].OwningProcess
    if (Test-OpenCodeBackend $candidate) {
      $listenerPid = $candidate
      break
    }
    Write-Host "BLOQUEADO: LISTENER AJENO O NO ATRIBUIBLE"
    Write-Host ("PID " + $candidate + " appeared on " + $TargetPort + " after start")
    exit 2
  }
}

if (-not $listenerPid) {
  Write-Host "ERROR: PROCESO NO INICIO / TIMEOUT"
  Write-Host ("No product listener on " + $LoopbackV4 + ":" + $TargetPort + " within " + $WaitSeconds + "s")
  Clear-StalePid
  exit 1
}

$still = @(Get-LoopbackListener -Port $TargetPort | Where-Object { $_.OwningProcess -eq $listenerPid })
if ($still.Count -eq 0 -or $listenerPid -le 0) {
  Write-Host "ERROR: PROCESO NO INICIO / TIMEOUT"
  Write-Host "Listener vanished before pid file write"
  Clear-StalePid
  exit 1
}

Write-PidRecord $listenerPid
Write-Host "ARRANCADO Y VERIFICADO"
Write-Host ("PID " + $listenerPid + " " + $LoopbackV4 + ":" + $TargetPort)
exit 0
