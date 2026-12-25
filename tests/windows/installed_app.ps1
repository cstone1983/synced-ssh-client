# Installs, uses, upgrades and uninstalls the real Windows build on a CI
# runner, with real mouse-and-keyboard input and no test code in the app.
#
#   pwsh tests/windows/installed_app.ps1 -Installer path\sshsync-setup-x.y.z.exe
#
# Needs tests/windows/servers.ps1 first. Never run it on a PC you use: it
# installs over and removes SSH Sync, and types into whatever has the focus.
param([Parameter(Mandatory)] [string] $Installer, [string] $Out = "$env:RUNNER_TEMP\installed-app")
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'Only for the CI runner.' }
New-Item -ItemType Directory -Force $Out | Out-Null

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class W {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [StructLayout(LayoutKind.Sequential)] struct KEYBDINPUT { public ushort vk, scan; public uint flags, time; public IntPtr extra; }
  [StructLayout(LayoutKind.Explicit, Size = 40)] struct INPUT { [FieldOffset(0)] public uint type; [FieldOffset(8)] public KEYBDINPUT ki; }
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowW(string cls, string title);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int hh, uint flags);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr h);
  [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint msg, IntPtr w, IntPtr l);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr LoadKeyboardLayoutW(string id, uint flags);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] static extern short VkKeyScanExW(char c, IntPtr layout);
  [DllImport("user32.dll")] static extern uint MapVirtualKeyExW(uint code, uint type, IntPtr layout);
  [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint n, INPUT[] inputs, int size);
  public static IntPtr Layout = IntPtr.Zero;
  static void Key(ushort vk, bool up) {
    var i = new INPUT { type = 1 };
    i.ki.vk = vk; i.ki.scan = (ushort)MapVirtualKeyExW(vk, 0, Layout);
    bool ext = vk == 0xA5 || (vk >= 0x21 && vk <= 0x2E);
    i.ki.flags = (up ? 2u : 0u) | (ext ? 1u : 0u);
    if (SendInput(1, new[] { i }, Marshal.SizeOf(typeof(INPUT))) != 1) throw new Exception("SendInput failed: " + Marshal.GetLastWin32Error());
    System.Threading.Thread.Sleep(8);
  }
  // Presses the listed virtual keys together.
  public static void Chord(params int[] vks) {
    foreach (var v in vks) Key((ushort)v, false);
    for (int i = vks.Length - 1; i >= 0; i--) Key((ushort)vks[i], true);
  }
  // Types text the way fingers do on the current layout.
  public static void Type(string s) {
    foreach (char c in s) {
      if (c == '\n') { Chord(0x0D); continue; }
      short k = VkKeyScanExW(c, Layout);
      if (k == -1) throw new Exception("No key for " + c);
      int mods = k >> 8;
      if ((mods & 6) == 6) Chord(0xA5, k & 0xFF);
      else if ((mods & 1) != 0) Chord(0xA0, k & 0xFF);
      else Chord(k & 0xFF);
    }
  }
}
'@

$pass = 'Installed-App-Pass-2026'
$appDir = "$env:LOCALAPPDATA\Programs\SSH Sync"
$exe = "$appDir\sshsync.exe"
$data = "$env:APPDATA\dev.sshsync\sshsync"
$uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{6B1D0C55-6E0F-4E0B-9C1A-5F3C7A2B91D4}_is1'
$scratch = 'C:\sshtest'
New-Item -ItemType Directory -Force $scratch | Out-Null
icacls $scratch /grant 'Everyone:(OI)(CI)F' | Out-Null
$results = [System.Collections.Generic.List[string]]::new()
$failures = 0
$n = 0

function Shot($name) {
  $script:n++
  $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
  $bmp = [System.Drawing.Bitmap]::new($b.Width, $b.Height)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($b.Left, $b.Top, 0, 0, $bmp.Size)
  $bmp.Save("$Out\$('{0:d2}' -f $script:n)-$name.png")
  if ($env:TEST_THUMBNAILS) {
    # Small copies in the log, for where artifacts can't be downloaded.
    $w = 760; $small = [System.Drawing.Bitmap]::new($bmp, $w, [int]($bmp.Height * $w / $bmp.Width))
    $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object MimeType -eq 'image/jpeg'
    $q = [System.Drawing.Imaging.EncoderParameters]::new(1)
    $q.Param[0] = [System.Drawing.Imaging.EncoderParameter]::new([System.Drawing.Imaging.Encoder]::Quality, [long] 45)
    $ms = [System.IO.MemoryStream]::new(); $small.Save($ms, $codec, $q)
    Write-Host "THUMB $('{0:d2}' -f $script:n)-$name $([Convert]::ToBase64String($ms.ToArray()))"
    $small.Dispose()
  }
  $g.Dispose(); $bmp.Dispose()
}
function Step($name, [scriptblock] $body) {
  Write-Host "STEP $name"
  try { & $body; $results.Add("- pass: $name") }
  catch {
    $script:failures++
    $results.Add("- **FAIL: $name**: $_")
    Write-Host "FAIL ${name}: $_`n$($_.ScriptStackTrace)"
    Shot "fail-$($name -replace '[^A-Za-z0-9]+','-')"
  }
  $results | Set-Content "$Out\summary.md"
}
function Note($t) { $results.Add("  - $t"); Write-Host "NOTE $t" }
function Check($ok, $what) { if (-not $ok) { throw $what } }
function Until([scriptblock] $ok, $what, $seconds = 40) {
  $end = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $end) { $v = & $ok; if ($v) { return $v }; Start-Sleep -Milliseconds 300 }
  throw "Timed out waiting for $what"
}
function Window($cls = 'SSHSYNC_MAIN_WINDOW') { $h = [W]::FindWindowW($cls, [NullString]::Value); if ($h -ne [IntPtr]::Zero) { $h } }
function Front($h) {
  # Windows lets a program take the foreground only after input; a tap of
  # Alt counts as input.
  for ($i = 0; $i -lt 10 -and [W]::GetForegroundWindow() -ne $h; $i++) { [W]::Chord(0x12); [W]::SetForegroundWindow($h) | Out-Null; Start-Sleep -Milliseconds 300 }
  Check ([W]::GetForegroundWindow() -eq $h) 'the app did not come to the front'
}
function Title($h) { $s = [System.Text.StringBuilder]::new(200); [W]::GetWindowTextW($h, $s, 200) | Out-Null; $s.ToString() }
function Rect($h) { $r = [W+RECT]::new(); [W]::GetWindowRect($h, [ref] $r) | Out-Null; $r }
# A copy of the database, read with Python (its WAL included).
function Kv($key) {
  $copy = "$env:RUNNER_TEMP\dbcopy"; Remove-Item -Recurse -Force $copy -ErrorAction SilentlyContinue
  New-Item -ItemType Directory $copy | Out-Null
  Copy-Item "$data\sshsync.db*" $copy
  python -c "import sqlite3,sys; r=sqlite3.connect(sys.argv[1]).execute('select value from kv where key=?',(sys.argv[2],)).fetchone(); print(r[0] if r else '')" "$copy\sshsync.db" $key
}
function RunInstaller($file, [string[]] $flags) {
  $p = Start-Process $file -ArgumentList $flags -PassThru
  if (-not $p.WaitForExit(180000)) { Shot 'installer-stuck'; throw "$file did not finish" }
  Check ($p.ExitCode -eq 0) "$file ended with $($p.ExitCode)"
}
function StartApp { Start-Process $exe | Out-Null; $h = Until { Window } 'the window'; Start-Sleep 3; Front $h; $h }
# Types a command in the open session and waits for the file it writes.
function Shell($text, $file, $expect) {
  Remove-Item "$scratch\$file" -ErrorAction SilentlyContinue
  [W]::Type("$text > /c/sshtest/$file`n")
  Until { (Test-Path "$scratch\$file") -and ((Get-Content "$scratch\$file" -Raw -Encoding utf8) ?? '').Trim() -eq $expect } "'$expect' in $file (has '$(Get-Content "$scratch\$file" -Raw -Encoding utf8 -ErrorAction SilentlyContinue)')" 20 | Out-Null
}
$TAB = 0x09; $ENTER = 0x0D; $SPACE = 0x20; $CTRL = 0xA2; $SHIFT = 0xA0; $ALT = 0xA4
$version = (Split-Path $Installer -Leaf) -replace '^sshsync-setup-', '' -replace '\.exe$', ''

# ---------------------------------------------------------------------------

Step 'Install the released 0.1.0 and create a vault in it' {
  $old = "$env:RUNNER_TEMP\old-setup.exe"
  Invoke-WebRequest 'https://github.com/cstone1983/synced-ssh-client/releases/download/windows-v0.1.0/sshsync-setup-0.1.0.exe' -OutFile $old
  RunInstaller $old @('/VERYSILENT', '/SP-', '/SUPPRESSMSGBOXES', '/CURRENTUSER')
  Check (Test-Path $exe) 'not installed'
  Start-Process $exe
  $h = Until { Window 'FLUTTER_RUNNER_WIN32_WINDOW' } 'the 0.1.0 window'
  Start-Sleep 4; Front $h
  [W]::Type($pass); [W]::Chord($TAB); [W]::Chord($TAB); [W]::Type($pass)
  [W]::Chord($TAB); [W]::Chord($TAB); [W]::Chord($SPACE); [W]::Chord($TAB)
  Start-Sleep 1; Shot 'old-onboarding'; [W]::Chord($ENTER)
  $script:keyslot = Until { Kv 'keyslot' } 'the vault'
  Start-Sleep 2; Shot 'old-unlocked'
}

Step 'Upgrade it the way the built-in updater does' {
  $p = Start-Process $Installer -ArgumentList '/SILENT', '/SP-', '/NOCANCEL', '/UPDATE=1' -PassThru
  Start-Sleep -Milliseconds 300
  Get-Process sshsync -ErrorAction SilentlyContinue | Stop-Process -Force   # the updater quits here
  if (-not $p.WaitForExit(180000)) { Shot 'update-stuck'; throw 'the installer did not finish' }
  Check ($p.ExitCode -eq 0) "installer ended with $($p.ExitCode)"
  $h = Until { Window } 'the new version to start by itself'
  Start-Sleep 4; Shot 'after-update'
  Check ((Title $h) -eq 'SSH Sync') "title is '$(Title $h)'"
  $v = (Get-Item $exe).VersionInfo
  Note "exe $($v.FileVersion), described as '$($v.FileDescription)'"
  Check ($v.FileVersion -like "$(($version -split '-')[0])*") "exe is $($v.FileVersion)"
  $u = Get-ItemProperty $uninstallKey
  Check ($u.DisplayVersion -eq $version) "Apps list says $($u.DisplayVersion)"
  Check ((Kv 'keyslot') -eq $keyslot) 'the vault changed'
}

Step 'The Visual C++ runtime comes with the app' {
  foreach ($d in 'msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll') { Check (Test-Path "$appDir\$d") "$d is missing" }
  $from = (Get-Process sshsync).Modules | Where-Object ModuleName -match '^(msvcp140|vcruntime140)' | ForEach-Object FileName
  Note ($from -join ', ')
  Check (-not ($from | Where-Object { -not $_.StartsWith($appDir, 'OrdinalIgnoreCase') })) 'a runtime file came from somewhere else'
}

Step 'Unlock, quick connect and log in, all from the keyboard' {
  $h = Window; Front $h
  [W]::Type($pass); [W]::Chord($ENTER); Start-Sleep 4
  Shot 'unlocked'
  [W]::Chord($CTRL, $SHIFT, [int][char]'T'); Start-Sleep 1
  [W]::Type("tester@127.0.0.1`n"); Start-Sleep 5
  Shot 'host-key'
  [W]::Chord($TAB); [W]::Chord($TAB); [W]::Chord($ENTER); Start-Sleep 4
  Shot 'password'
  [W]::Type("Harbor-Gull-7!`n"); Start-Sleep 6
  Shot 'connected'
  Shell 'echo typed-$((20+22))' 'one.txt' 'typed-42'
  Shot 'terminal'
}

Step 'Fast typing loses and doubles nothing' {
  $line = 'The_quick_brown_fox-JUMPS_over.13+lazy=dogs,ABCdefGHIjkl;0123456789'
  Shell "echo '$line'" 'fast.txt' $line
}

Step 'Ctrl+C interrupts, Ctrl+A goes to the start of the line, Alt+. repeats the last word' {
  [W]::Type("sleep 300`n"); Start-Sleep 1; [W]::Chord($CTRL, [int][char]'C'); Start-Sleep 1
  Shell 'echo free' 'intr.txt' 'free'
  [W]::Type('two > /c/sshtest/ctrla.txt'); [W]::Chord($CTRL, [int][char]'A'); [W]::Type("echo `n")
  Until { (Get-Content "$scratch\ctrla.txt" -ErrorAction SilentlyContinue) -eq 'two' } 'Ctrl+A' 10 | Out-Null
  [W]::Type("echo last-word`n"); Start-Sleep 1; [W]::Type('echo '); [W]::Chord($ALT, 0xBE)
  Shell '' 'altdot.txt' 'last-word'
}

Step 'AltGr characters and dead keys (US-International layout)' {
  $h = Window
  [W]::Layout = [W]::LoadKeyboardLayoutW('00020409', 1)
  [W]::PostMessageW($h, 0x50, [IntPtr]::Zero, [W]::Layout) | Out-Null   # WM_INPUTLANGCHANGEREQUEST
  Start-Sleep 1
  # ' then e gives é; AltGr+5 gives €; ' then space gives '.
  [W]::Type('echo a'); [W]::Chord(0xDE); [W]::Chord([int][char]'E'); [W]::Chord(0xA5, [int][char]'5')
  [W]::Type("z > /c/sshtest/intl.txt`n"); Start-Sleep 2
  Shot 'dead-keys'
  $got = "$(Get-Content "$scratch\intl.txt" -Raw -Encoding utf8 -ErrorAction SilentlyContinue)".Trim()
  # An unfinished quote would hold up the steps after this one.
  [W]::Chord($CTRL, [int][char]'C')
  [W]::Layout = [W]::LoadKeyboardLayoutW('00000409', 1)
  [W]::PostMessageW($h, 0x50, [IntPtr]::Zero, [W]::Layout) | Out-Null
  Start-Sleep 1
  Check ($got -eq "a$([char]0xE9)$([char]0x20AC)z") "typed aé€z, the shell got '$got'"
}

Step 'A second start brings the first window forward' {
  $before = (Get-Process sshsync).Id
  $p = Start-Process $exe -PassThru
  Check ($p.WaitForExit(15000)) 'a second copy keeps running'
  Check (@(Get-Process sshsync).Count -eq 1 -and (Get-Process sshsync).Id -eq $before) 'more than one copy'
}

Step 'Locking Windows locks the vault, and the session stays open' {
  $h = Window; Front $h
  [W]::PostMessageW($h, 0x2B1, [IntPtr] 7, [IntPtr]::Zero) | Out-Null   # WM_WTSSESSION_CHANGE, WTS_SESSION_LOCK
  Start-Sleep 2; Shot 'locked'
  Remove-Item "$scratch\locked.txt" -ErrorAction SilentlyContinue
  [W]::Type($pass); [W]::Chord($ENTER); Start-Sleep 4
  Shot 'unlocked-again'
  Shell 'echo still-here' 'after.txt' 'still-here'
}

Step 'Closing asks while a session is open; position and size come back' {
  $h = Window; Front $h
  [W]::SetWindowPos($h, [IntPtr]::Zero, 60, 40, 940, 640, 0x14) | Out-Null; Start-Sleep 1
  $was = Rect $h
  [W]::Chord($ALT, 0x73); Start-Sleep 2   # Alt+F4
  Shot 'close-question'
  Check (Get-Process sshsync -ErrorAction SilentlyContinue) 'it closed without asking'
  [W]::Chord($TAB); [W]::Chord($TAB); [W]::Chord($ENTER)
  Until { -not (Get-Process sshsync -ErrorAction SilentlyContinue) } 'the app to close' 15 | Out-Null
  Check ((Kv 'open_sessions') -eq '0') "open_sessions is $(Kv 'open_sessions')"
  $h = StartApp
  $now = Rect $h
  Note "$($was.L),$($was.T) $($was.R - $was.L)x$($was.B - $was.T), then $($now.L),$($now.T) $($now.R - $now.L)x$($now.B - $now.T)"
  Check ($was.L -eq $now.L -and $was.T -eq $now.T -and $was.R -eq $now.R -and $was.B -eq $now.B) 'the window moved'
  [W]::ShowWindow($h, 3) | Out-Null; Start-Sleep 1
  [W]::Chord($ALT, 0x73)
  Until { -not (Get-Process sshsync -ErrorAction SilentlyContinue) } 'the app to close without a question' 15 | Out-Null
  $h = StartApp
  Check ([W]::IsZoomed($h)) 'it did not reopen maximized'
  Shot 'maximized'
}

Step 'Running the installer by hand closes the open app first' {
  Check (Get-Process sshsync -ErrorAction SilentlyContinue) 'the app is not running'
  RunInstaller $Installer @('/VERYSILENT', '/SP-', '/SUPPRESSMSGBOXES')
  Check (-not (Get-Process sshsync -ErrorAction SilentlyContinue)) 'the app is still running'
  Check ((Kv 'keyslot') -eq $keyslot) 'the vault changed'
}

Step 'Uninstall removes the program and keeps the vault' {
  $u = (Get-ItemProperty $uninstallKey).UninstallString.Trim('"')
  Start-Process $u -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES' -Wait
  Until { -not (Test-Path $exe) } 'the files to go' | Out-Null
  Start-Sleep 2
  Check (-not (Test-Path $uninstallKey)) 'still in the Apps list'
  Check (-not (Test-Path "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\SSH Sync")) 'the Start menu folder stayed'
  $left = Get-ChildItem -Recurse $appDir -ErrorAction SilentlyContinue
  Check (-not $left) "left behind: $($left.FullName -join ', ')"
  Check (-not (Test-Path 'HKCU:\Software\dev.sshsync')) 'the window position stayed in the registry'
  Check ((Kv 'keyslot') -eq $keyslot) 'the vault is gone'
}

Step 'A fresh install finds the kept vault' {
  RunInstaller $Installer @('/VERYSILENT', '/SP-', '/SUPPRESSMSGBOXES')
  $h = StartApp
  Shot 'fresh-install'
  $r = Rect $h
  Note "first window $($r.R - $r.L)x$($r.B - $r.T) on $([System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea)"
  Check ((Kv 'keyslot') -eq $keyslot) 'the vault changed'
  Get-Process sshsync | Stop-Process -Force
}

$results | Set-Content "$Out\summary.md"
if ($failures) { throw "$failures step(s) failed" }
