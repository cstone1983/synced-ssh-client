; Inno Setup script for the Windows build.
; Build the app first (flutter build windows --release), then:
;   iscc /DAppVersion=0.2.0 app\installer\sshsync.iss
; CI passes the version (the windows-v tag, or pubspec's version) and checks
; install, upgrade over the previous release and uninstall (tests/windows).
; The app's built-in updater runs this installer with /SILENT /UPDATE=1: it
; upgrades the existing install in place and starts the app again.
#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
; The numeric part, for the installer's own file version.
#define DashPos Pos("-", AppVersion)
#define NumericVersion DashPos > 0 ? Copy(AppVersion, 1, DashPos - 1) : AppVersion

[Setup]
AppId={{6B1D0C55-6E0F-4E0B-9C1A-5F3C7A2B91D4}
AppName=SSH Sync
AppVersion={#AppVersion}
AppVerName=SSH Sync {#AppVersion}
AppPublisher=SSH Sync
AppPublisherURL=https://cstone1983.github.io/synced-ssh-client/
AppSupportURL=https://github.com/cstone1983/synced-ssh-client/issues
AppUpdatesURL=https://github.com/cstone1983/synced-ssh-client/releases
VersionInfoVersion={#NumericVersion}
VersionInfoDescription=SSH Sync installer
VersionInfoProductName=SSH Sync
DefaultDirName={autopf}\SSH Sync
DefaultGroupName=SSH Sync
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
OutputDir=..\build\installer
OutputBaseFilename=sshsync-setup-{#AppVersion}
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\sshsync.exe
UninstallDisplayName=SSH Sync
Compression=lzma2
SolidCompression=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
WizardStyle=modern
; A running copy is asked to close (it does on WM_ENDSESSION) rather than
; leaving half-replaced files. It is started again by [Run], not by Windows.
CloseApplications=yes
CloseApplicationsFilter=*.exe,*.dll
RestartApplications=no

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; Flags: unchecked

[InstallDelete]
; Files a newer version no longer ships must not linger next to it.
Type: filesandordirs; Name: "{app}\data"
Type: files; Name: "{app}\*.dll"

[Files]
Source: "..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{group}\SSH Sync"; Filename: "{app}\sshsync.exe"
Name: "{autodesktop}\SSH Sync"; Filename: "{app}\sshsync.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\sshsync.exe"; Description: "Start SSH Sync"; Flags: nowait postinstall skipifsilent
Filename: "{app}\sshsync.exe"; Flags: nowait runasoriginaluser; Check: IsAppUpdate

[Code]
const
  // Held by the app while it runs: app/windows/runner/desktop.cpp.
  RunningMutex = 'dev.sshsync.sshsync.app';

function IsAppUpdate: Boolean;
begin
  Result := WizardSilent and (ExpandConstant('{param:UPDATE|0}') = '1');
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  I: Integer;
begin
  // The updater starts this installer and then quits. Give it a moment, so
  // its files aren't in use.
  if IsAppUpdate then
    for I := 1 to 50 do
    begin
      if not CheckForMutexes(RunningMutex) then
        Break;
      Sleep(200);
    end;
  Result := '';
end;

function InitializeUninstall: Boolean;
begin
  Result := True;
  while CheckForMutexes(RunningMutex) do
  begin
    if SuppressibleMsgBox('SSH Sync is running. Close it, then press Retry.',
      mbError, MB_RETRYCANCEL, IDCANCEL) <> IDRETRY then
    begin
      Result := False;
      Exit;
    end;
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Data: String;
begin
  if CurUninstallStep <> usPostUninstall then
    Exit;
  RegDeleteKeyIncludingSubkeys(HKEY_CURRENT_USER, 'Software\dev.sshsync\sshsync');
  RegDeleteKeyIfEmpty(HKEY_CURRENT_USER, 'Software\dev.sshsync');
  // The vault stays unless the person says otherwise: a deleted vault can't
  // be recovered. A silent uninstall always keeps it.
  Data := ExpandConstant('{userappdata}\dev.sshsync\sshsync');
  if not UninstallSilent and DirExists(Data) and (SuppressibleMsgBox(
    'Also delete your vault from this PC?' + #13#10#13#10 +
    'It holds your saved hosts, passwords and keys. Unless you sync them to another device or have a backup, they are gone for good.' + #13#10#13#10 +
    'Choose No to keep it for the next time you install SSH Sync.',
    mbConfirmation, MB_YESNO or MB_DEFBUTTON2, IDNO) = IDYES) then
  begin
    DelTree(Data, True, True, True);
    RemoveDir(ExpandConstant('{userappdata}\dev.sshsync'));
  end;
end;
