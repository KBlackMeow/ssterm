$ErrorActionPreference = "Stop"

$repoRoot = $PSScriptRoot
$appName = "SSTerm"

# Read version from pubspec.yaml (strips the +build suffix)
$version = (Select-String -Path (Join-Path $repoRoot "pubspec.yaml") -Pattern "^version:").Line `
    -replace "^version:\s*", "" `
    -replace "\+.*$", "" `
    -replace "\s", ""

$outputBaseName = "$appName-$version"
$exeName = "$outputBaseName.exe"

Write-Host "==> Building $appName $version"

Push-Location $repoRoot
try {
    flutter build windows --release
    if ($LASTEXITCODE -ne 0) {
        exit $LASTEXITCODE
    }

    Write-Host "==> Creating installer"
    iscc "/DMyAppVersion=$version" "/F$outputBaseName" installer.iss
    if ($LASTEXITCODE -ne 0) {
        exit $LASTEXITCODE
    }
}
finally {
    Pop-Location
}

Write-Host "==> Done: dist/$exeName"
