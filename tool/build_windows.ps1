# Windows x64 portable build. Run from a clean checkout with Flutter 3.50.3.
param(
    [string]$Flutter = 'flutter.bat',
    [string]$OutDir = "$PSScriptRoot/../build/packages"
)
$ErrorActionPreference = 'Stop'

function Confirm-GameClosed {
    if (Get-Process cs2,AzurPromilia -ErrorAction SilentlyContinue) {
        throw 'Close cs2 and AzurPromilia before building.'
    }
}

function Test-ReleaseBundle($release, $vs) {
    foreach ($name in 'pica_comic.exe','flutter_windows.dll','sqlite3.dll','zip_flutter.dll',
            'flutter_qjs_plugin.dll','WebView2Loader.dll','data/app.so','data/icudtl.dat',
            'data/flutter_assets/AssetManifest.bin') {
        if (!(Test-Path -LiteralPath "$release/$name" -PathType Leaf) -or
            !(Get-Item -LiteralPath "$release/$name").Length) { throw "Missing or empty: $name" }
    }
    $dump = Get-ChildItem "$vs/VC/Tools/MSVC/*/bin/Hostx64/x64/dumpbin.exe" |
        Sort-Object FullName -Descending | Select-Object -First 1
    $crt = Get-ChildItem "$vs/VC/Redist/MSVC/*/x64/Microsoft.VC*.CRT" -Directory |
        Sort-Object FullName -Descending | Select-Object -First 1
    if (!$dump -or !$crt) { throw 'MSVC x64 dumpbin or redistributable files missing.' }
    # Ship the runtime even if this PC already has a global copy.
    Copy-Item "$($crt.FullName)/*.dll" $release -Force
    $system = @()
    $binaries = @(Get-ChildItem "$release/*" -File -Include *.exe,*.dll)
    foreach ($binary in $binaries) {
        $lines = & $dump.FullName /nologo /dependents $binary.FullName
        if ($LASTEXITCODE) { throw "Cannot inspect $binary" }
        foreach ($line in $lines) {
            if ($line -notmatch '^\s+([\w.-]+\.dll)\s*$') { continue }
            $dll = $Matches[1]
            if ((Test-Path "$release/$dll" -PathType Leaf) -or $dll -match '^(api|ext)-ms-') { continue }
            if (!(Test-Path "$env:SystemRoot/System32/$dll" -PathType Leaf)) { throw "$binary requires $dll" }
            $system += $dll
        }
    }
    if (!$system) { throw 'No system imports found. Check dumpbin output.' }
    "Checked $($binaries.Count) binaries. System32: $(($system | Sort-Object -Unique) -join ', ')"
}

$Flutter = (Get-Command $Flutter -CommandType Application).Source
$OutDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)
$oldCL = $env:CL
$oldPath = $env:Path
$restore = $false
Push-Location (Split-Path $PSScriptRoot)
try {
    $dirty = git status --porcelain --untracked-files=all
    if ($LASTEXITCODE -or $dirty) { throw 'A clean Git worktree and index are required.' }
    $ref = git rev-parse --short=8 HEAD
    if ($LASTEXITCODE) { throw 'Cannot identify HEAD.' }
    Confirm-GameClosed
    $vs = & "${env:ProgramFiles(x86)}/Microsoft Visual Studio/Installer/vswhere.exe" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (!$vs) { throw 'Visual Studio C++ tools missing.' }
    $release = "$PWD/build/windows/x64/runner/Release"
    $zip = Join-Path $OutDir "PicaComic-windows-x64-$ref.zip"
    if ($zip.StartsWith([IO.Path]::GetFullPath($release) + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Choose an output directory outside the Release folder.'
    }
    $restore = $true
    & "$PSScriptRoot/get_packages.ps1" -Flutter $Flutter -InPlace
    # inappwebview looks for NuGet before local_auth_windows fetches it.
    # Use the same pinned build dependency, scoped to this process.
    if (!(Get-Command nuget.exe -ErrorAction SilentlyContinue)) {
        $tools = New-Item -ItemType Directory -Force build/nuget
        $nuget = Join-Path $tools.FullName 'nuget.exe'
        $hash = '04eb6c4fe4213907e2773e1be1bbbd730e9a655a3c9c58387ce8d4a714a5b9e1'
        if (!(Test-Path $nuget) -or (Get-FileHash $nuget).Hash -ne $hash) {
            Invoke-WebRequest -UseBasicParsing -Uri 'https://dist.nuget.org/win-x86-commandline/v6.0.0/nuget.exe' -OutFile "$nuget.part"
            if ((Get-FileHash "$nuget.part").Hash -ne $hash) { throw "Unexpected hash for $nuget" }
            Move-Item "$nuget.part" $nuget -Force
        }
        $env:Path = "$($tools.FullName);$oldPath"
    }
    Confirm-GameClosed
    $env:CL = '/MP4 /utf-8 /D_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    & $Flutter build windows --release --no-pub
    if ($LASTEXITCODE) { throw 'Windows build failed.' }
    "Build time: $($timer.Elapsed)"
    Test-ReleaseBundle $release $vs
    New-Item -ItemType Directory -Force $OutDir | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $tmp = Join-Path $OutDir "$([guid]::NewGuid()).zip"
    try {
        [IO.Compression.ZipFile]::CreateFromDirectory($release, $tmp)
        Move-Item -LiteralPath $tmp -Destination $zip -Force
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp }
    }
    "ZIP: $zip ($((Get-Item -LiteralPath $zip).Length) bytes)"
} finally {
    $env:CL = $oldCL
    $env:Path = $oldPath
    Pop-Location
    if ($restore) {
        git -C (Split-Path $PSScriptRoot) restore --worktree -- pubspec.lock analysis_options.yaml 'linux/flutter/generated*' 'windows/flutter/generated*' macos/Flutter/GeneratedPluginRegistrant.swift
        if ($LASTEXITCODE) { throw 'Failed to restore generated files.' }
    }
}
