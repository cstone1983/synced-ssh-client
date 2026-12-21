# Throwaway servers for the Windows test, on the CI runner itself: Windows'
# own OpenSSH server on port 22 with a "tester" account (Git's bash as its
# shell), and the real sync server from server/ on 127.0.0.1:8080.
# Never run this on a PC you use: it adds an account and opens an SSH server.
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'Only for the CI runner.' }

if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
  Write-Host 'Adding the OpenSSH server'
  Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null
}
# 14 characters at most, or "net user" stops to ask about old Windows.
net user tester 'Tester-Pass-1!' /add | Out-Null
New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -PropertyType String -Force `
  -Value 'C:\Program Files\Git\bin\bash.exe' | Out-Null
Start-Service sshd
Get-Service sshd | Format-Table -AutoSize

$data = Join-Path $env:RUNNER_TEMP 'syncdata'
New-Item -ItemType Directory -Force $data | Out-Null
$env:SSHSYNC_DB_PATH = Join-Path $data 'sshsync.db'
$env:SSHSYNC_RATE_LIMIT = 'off'
"SSHSYNC_DB_PATH=$env:SSHSYNC_DB_PATH" | Out-File $env:GITHUB_ENV -Append -Encoding utf8
"SSHSYNC_RATE_LIMIT=off" | Out-File $env:GITHUB_ENV -Append -Encoding utf8
$server = Join-Path $env:GITHUB_WORKSPACE 'server'
Push-Location $server
uv sync --quiet
Pop-Location
Start-Process -FilePath "$server\.venv\Scripts\python.exe" -WorkingDirectory $server -WindowStyle Hidden `
  -ArgumentList '-m','uvicorn','app.main:create_app','--factory','--host','127.0.0.1','--port','8080','--no-access-log' `
  -RedirectStandardOutput "$data\out.log" -RedirectStandardError "$data\err.log"

for ($i = 0; $i -lt 60; $i++) {
  try { if ((Invoke-WebRequest 'http://127.0.0.1:8080/healthz' -UseBasicParsing).StatusCode -eq 200) { break } } catch {}
  Start-Sleep 1
}
(Invoke-WebRequest 'http://127.0.0.1:8080/healthz' -UseBasicParsing).Content
if (-not (Test-NetConnection 127.0.0.1 -Port 22).TcpTestSucceeded) { throw 'sshd is not listening' }
