#ifndef MyAppVersion
  #define MyAppVersion "0.0.0"
#endif

[Setup]
AppName=SSTerm
AppVersion={#MyAppVersion}
DefaultDirName={autopf}\ssterm
DefaultGroupName=SSTerm
OutputDir=dist
OutputBaseFilename=SSTerm-{#MyAppVersion}
Compression=lzma
SolidCompression=yes
WizardStyle=modern
PrivilegesRequired=admin
SetupIconFile=windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\ssterm.exe

[Files]
Source: "build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "windows\runner\resources\app_icon.ico"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{group}\SSTerm"; Filename: "{app}\ssterm.exe"; IconFilename: "{app}\app_icon.ico"
Name: "{commondesktop}\SSTerm"; Filename: "{app}\ssterm.exe"; IconFilename: "{app}\app_icon.ico"

[Run]
Filename: "{app}\ssterm.exe"; Description: "Run SSTerm"; Flags: nowait postinstall skipifsilent
