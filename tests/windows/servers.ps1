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
# 14 characters at most, or "net user" stops to ask about old Windows, and
# without the account's own name in it, or Windows refuses the password.
net user tester 'Harbor-Gull-7!' /add | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Could not add the tester account.' }
# Windows Server 2025 lets only administrators and this group log in over SSH.
if (Get-LocalGroup 'OpenSSH Users' -ErrorAction SilentlyContinue) {
  Add-LocalGroupMember -Group 'OpenSSH Users' -Member tester
}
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
# Through cmd, so the output goes straight to files: with PowerShell's own
# redirection the server loses its output, and dies, when this step ends.
Start-Process cmd -WorkingDirectory $server -WindowStyle Hidden -ArgumentList ('/c "' +
  ".venv\Scripts\python.exe -m uvicorn app.main:create_app --factory --host 127.0.0.1 --port 8080 --no-access-log > `"$data\out.log`" 2> `"$data\err.log`"" + '"')

for ($i = 0; $i -lt 60; $i++) {
  try { if ((Invoke-WebRequest 'http://127.0.0.1:8080/healthz' -UseBasicParsing).StatusCode -eq 200) { break } } catch {}
  Start-Sleep 1
}
(Invoke-WebRequest 'http://127.0.0.1:8080/healthz' -UseBasicParsing).Content
if (-not (Test-NetConnection 127.0.0.1 -Port 22).TcpTestSucceeded) { throw 'sshd is not listening' }
ssh -V
ssh-keyscan -T 10 127.0.0.1

# The home network at the far end of the VPN, with this machine's SSH server.
Push-Location (Join-Path $env:GITHUB_WORKSPACE 'packages\homevpn\go')
go build -o "$data\testhome.exe" ./testhome
if ($LASTEXITCODE -ne 0) { throw 'testhome did not build' }
Pop-Location
Start-Process cmd -WindowStyle Hidden -ArgumentList ('/c "' +
  "`"$data\testhome.exe`" -udp 51820 -control 127.0.0.1:9200 -map 22=127.0.0.1:22 > `"$data\testhome.log`" 2>&1" + '"')

# Log in once with a stock ssh client, so a failure later is the app's.
$ask = Join-Path $env:RUNNER_TEMP 'askpass.sh'
"#!/bin/sh`necho 'Harbor-Gull-7!'`n" | Set-Content $ask -NoNewline
$env:SSH_ASKPASS = $ask -replace '\\', '/'
$env:SSH_ASKPASS_REQUIRE = 'force'
$who = & 'C:\Program Files\Git\usr\bin\ssh.exe' -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null `
  -o ConnectTimeout=10 -o NumberOfPasswordPrompts=1 -o PreferredAuthentications=password tester@127.0.0.1 whoami
Write-Host "ssh logged in as: $who"
if ("$who" -notmatch 'tester') {
  Get-Content 'C:\ProgramData\ssh\sshd_config' | Where-Object { $_ -and $_ -notmatch '^\s*#' }
  Get-WinEvent -LogName OpenSSH/Operational -MaxEvents 20 | Format-List TimeCreated, Message
  throw 'The SSH server refuses the tester account.'
}
