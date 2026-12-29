# Builds the ZIP and QuickJS DLLs for tests from the locked package sources.
# Needs CMake and the C++ tools of Visual Studio, and packages
# installed by get_packages.ps1. Pass the directory to check.ps1 -NativeLibs.
param([Parameter(Mandatory)][string]$OutDir)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot

$config = Get-Content "$root/.dart_tool/package_config.json" -Raw | ConvertFrom-Json
$package = $config.packages | Where-Object name -eq 'zip_flutter'
$source = ([Uri]$package.rootUri).LocalPath.TrimEnd('\', '/')
Write-Host "Source: $(Split-Path $source -Leaf)"

$build = "$root/build/zip_library"
cmake -S "$source/src" -B $build -A x64
if ($LASTEXITCODE -ne 0) { throw 'CMake could not configure zip_flutter.' }
cmake --build $build --config Release
if ($LASTEXITCODE -ne 0) { throw 'zip_flutter could not be compiled.' }
New-Item -ItemType Directory -Force $OutDir | Out-Null
Copy-Item "$build/Release/zip_flutter.dll" $OutDir

# The Dart bindings load this DLL by its Windows plugin name. Flutter's
# window registrar is not used by the test runner.
$qjs = $config.packages | Where-Object name -eq 'flutter_qjs'
$cxx = Join-Path ([Uri]$qjs.rootUri).LocalPath 'cxx'
$build = "$root/build/qjs_library"
cmake -S "$PSScriptRoot/qjs" -B $build -A x64 "-DQJS_SOURCE:PATH=$cxx"
if ($LASTEXITCODE -ne 0) { throw 'CMake could not configure QuickJS.' }
cmake --build $build --config Release
if ($LASTEXITCODE -ne 0) { throw 'QuickJS could not be compiled.' }
Copy-Item "$build/Release/flutter_qjs_plugin.dll" $OutDir
