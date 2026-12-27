; Inno Setup script — Onswitchopensips Softphone
; Compile with: ISCC.exe Onswitchopensips.iss
; Expects published files in ..\dist\OnswitchopensipsSoftphone\

#define MyAppName "Onswitchopensips Softphone"
#define MyAppVersion "1.0.0"
#define MyAppPublisher "Onswitchopensips"
#define MyAppExeName "OnswitchopensipsSoftphone.exe"

[Setup]
AppId={{A7C3E2B1-9F44-4D18-9C2E-Onswitch OpenSIPSSOFT01}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={autopf}\Onswitchopensips Softphone
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
OutputDir=..\dist
OutputBaseFilename=OnswitchopensipsSetup
Compression=lzma
SolidCompression=yes
WizardStyle=modern
PrivilegesRequired=admin
ArchitecturesInstallIn64BitMode=x64compatible
SetupIconFile=
UninstallDisplayIcon={app}\{#MyAppExeName}

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"; GroupDescription: "Additional icons:"
Name: "startup"; Description: "Start with Windows"; GroupDescription: "Startup:"; Flags: unchecked

[Files]
Source: "..\dist\OnswitchopensipsSoftphone\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon
Name: "{userstartup}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: startup

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "Launch Onswitchopensips Softphone"; Flags: nowait postinstall skipifsilent

[Code]
function InitializeSetup(): Boolean;
begin
  Result := True;
  MsgBox('Onswitchopensips Softphone requires Microsoft Edge WebView2 Runtime (usually already installed on Windows 10/11).', mbInformation, MB_OK);
end;
