# Installs the packages of pubspec.lock without changing any tracked file.
#
# A Flutter SDK dictates the versions of a few packages, and pubspec.lock was
# written with an older SDK. flutter_sdk.lock holds what Flutter 3.50.3 asks
# for, hashes included. Both files together are enforced, nothing floats.
param(
    [string]$Flutter = 'flutter.bat',
    # Overwrites pubspec.lock and the generated plugin files. Only meant for a
    # checkout that is thrown away, "flutter build" needs these files.
    [switch]$InPlace
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$utf8 = New-Object System.Text.UTF8Encoding $false

$lock = [IO.File]::ReadAllText("$root/pubspec.lock").Replace("`r`n", "`n")
$sdk = [IO.File]::ReadAllText("$PSScriptRoot/flutter_sdk.lock").Replace("`r`n", "`n")
foreach ($entry in [regex]::Matches($sdk, '(?m)^  (\w+):\n(?:    .*\n)+')) {
    $old = [regex]::Match($lock, "(?m)^  $($entry.Groups[1].Value):\n(?:    .*\n)+")
    if ($old.Success) {
        $lock = $lock.Remove($old.Index, $old.Length).Insert($old.Index, $entry.Value)
    } else {
        $lock = $lock.Replace("`npackages:`n", "`npackages:`n" + $entry.Value)
    }
}

# Pub also rewrites analysis_options.yaml and the plugin registrants, so it
# works on a copy and only its result is taken over.
$dir = $root
if (-not $InPlace) {
    $dir = "$root/.dart_tool/pica_packages"
    New-Item -ItemType Directory -Force $dir | Out-Null
    Copy-Item "$root/pubspec.yaml" $dir
}
[IO.File]::WriteAllText("$dir/pubspec.lock", $lock, $utf8)

Push-Location $dir
try {
    $ErrorActionPreference = 'Continue'
    $output = & $Flutter pub get --offline --enforce-lockfile 2>&1
    if ($LASTEXITCODE -ne 0) {
        # Not everything is in the package cache yet.
        $output = & $Flutter pub get --enforce-lockfile 2>&1
    }
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
} finally {
    Pop-Location
}
if ($code -ne 0) {
    $output | ForEach-Object { Write-Host "$_" }
    throw 'The locked packages could not be installed. They are for Flutter 3.50.3, with another version tool/flutter_sdk.lock has to be updated.'
}
if (-not $InPlace) {
    foreach ($name in 'package_config.json', 'package_graph.json') {
        Copy-Item "$dir/.dart_tool/$name" "$root/.dart_tool/$name"
    }
}
