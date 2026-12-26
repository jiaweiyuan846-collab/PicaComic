# The gate: all tests and the static analysis, the same command on a computer
# and on GitHub. Exits with 0 only if everything passed. See AGENTS.md.
#
#   powershell -ExecutionPolicy Bypass -File tool/check.ps1 -NativeLibs <dir>
param(
    # Flutter 3.50.3
    [string]$Flutter = $(if ($env:PICA_FLUTTER) { $env:PICA_FLUTTER } else { 'flutter.bat' }),
    # Directory with zip_flutter.dll, see build_zip_library.ps1.
    [string]$NativeLibs = $env:PICA_NATIVE_LIBS,
    [int]$Jobs = 2,
    # Accepts the current analyzer issues as the new baseline.
    [switch]$UpdateBaseline
)
$ErrorActionPreference = 'Stop'

# Only these tests may be skipped. Everything else that did not run fails.
$allowedSkips = @(
    # Needs a graphics card, PicaHD.exe (PICA_HD_EXE) and sample pictures.
    'test/hd_test.dart: real Windows DirectML loopback with pinned TLS, rejection, batch and offline reading'
)

$root = (Resolve-Path (Split-Path $PSScriptRoot)).Path
$baselineFile = "$PSScriptRoot/analyze_baseline.txt"
$logs = "$root/build/check"
$utf8 = New-Object System.Text.UTF8Encoding $false
$oldPath = $env:PATH
$oldEncoding = [Console]::OutputEncoding
$problems = New-Object System.Collections.Generic.List[string]

function Start-Flutter([string]$Name, [string[]]$Arguments) {
    $process = Start-Process $Flutter $Arguments -WorkingDirectory $root -NoNewWindow -PassThru `
        -RedirectStandardOutput "$logs/$Name.log" -RedirectStandardError "$logs/$Name.err.log"
    # Windows PowerShell loses the exit code unless the handle was read.
    $null = $process.Handle
    $process
}

function Get-ShortPath([string]$Text) {
    $Text.Replace('\', '/').Replace($root.Replace('\', '/') + '/', '')
}

function Read-Lines([string]$File) {
    if (Test-Path $File) { [IO.File]::ReadAllLines($File, $utf8) }
}

# Every test that ran, from the JSON report.
function Read-Tests {
    $suites = @{}; $names = @{}; $errors = @{}
    $result = @{ Passed = @(); Failed = @(); Skipped = @(); Finished = $false }
    foreach ($line in Read-Lines "$logs/tests.json") {
        try { $event = $line | ConvertFrom-Json } catch { continue }
        switch ($event.type) {
            'suite' { $suites[$event.suite.id] = Get-ShortPath $event.suite.path }
            'testStart' {
                $test = $event.test
                $names[$test.id] = @{
                    Name = "$($suites[$test.suiteID]): $(if ($test.name -like 'loading *') { '(loading)' } else { $test.name })"
                    Reason = $test.metadata.skipReason
                }
            }
            'error' { $errors[$event.testID] = "$($errors[$event.testID])$($event.error)`n" }
            'testDone' {
                $test = $names[$event.testID]
                if ($event.skipped) { $result.Skipped += $test }
                elseif ($event.result -eq 'success' -and -not $errors.ContainsKey($event.testID)) {
                    if (-not $event.hidden) { $result.Passed += $test }
                } elseif (-not $errors.ContainsKey($event.testID)) { $errors[$event.testID] = $event.result }
            }
            'done' { $result.Finished = $true; $result.Success = $event.success }
        }
    }
    # Includes errors that were thrown after a test was reported as passed.
    foreach ($id in $errors.Keys) {
        $result.Failed += @{ Name = $names[$id].Name; Error = $errors[$id] }
    }
    $result
}

function Read-Issues {
    foreach ($line in Read-Lines "$logs/analyze.log") {
        if ($line -match '^\s*(info|warning|error) \S+ (.+) \S+ (\S.*?):(\d+):\d+ \S+ (\w+)\s*$') {
            $file = $Matches[3].Replace('\', '/')
            [pscustomobject]@{
                Severity = $Matches[1]
                Key = "$($Matches[1]) $($Matches[5]) $file"
                Text = "${file}:$($Matches[4]) $($Matches[2])"
                Ignored = $Matches[1] -eq 'info' -and $Matches[5] -eq 'deprecated_member_use' -and $Matches[2] -like "'package:flutter/material.dart' is deprecated*"
            }
        }
    }
}

try {
    [Console]::OutputEncoding = $utf8
    New-Item -ItemType Directory -Force $logs | Out-Null
    Get-ChildItem $logs -File | Remove-Item
    if ($NativeLibs) {
        $NativeLibs = (Resolve-Path $NativeLibs).Path
        if (-not (Test-Path "$NativeLibs/zip_flutter.dll")) { throw "zip_flutter.dll is not in $NativeLibs" }
        $env:PATH = "$NativeLibs;$env:PATH"
    }
    & "$PSScriptRoot/get_packages.ps1" -Flutter $Flutter

    Write-Host '正在同时跑测试和静态检查，完整日志在 build/check。'
    $analyze = Start-Flutter 'analyze' 'analyze', '--no-pub', '--no-fatal-infos', '--no-fatal-warnings'
    $test = Start-Flutter 'test' 'test', '--no-pub', '-j', "$Jobs", '--reporter', 'expanded', '--file-reporter', 'json:build/check/tests.json'
    $analyze.WaitForExit()
    $test.WaitForExit()

    $tests = Read-Tests
    foreach ($failed in $tests.Failed) {
        Write-Host "`n[没过] $($failed.Name)"
        ($failed.Error.TrimEnd() -split "`r?`n") | Select-Object -First 15 | ForEach-Object { Write-Host "    $_" }
        $problems.Add("测试没过：$($failed.Name)")
    }
    $badSkips = @($tests.Skipped | Where-Object { $allowedSkips -notcontains $_.Name })
    foreach ($skipped in $badSkips) {
        $problems.Add("测试被跳过：$($skipped.Name)$(if ($skipped.Reason) { "（$($skipped.Reason)）" })")
    }
    if (-not $tests.Finished) { $problems.Add('测试中途断了，没有跑完，看 build/check/test.log 和 test.err.log') }
    elseif ($tests.Passed.Count -eq 0) { $problems.Add('一项测试都没有通过') }
    elseif (($test.ExitCode -ne 0 -or -not $tests.Success) -and $tests.Failed.Count -eq 0) {
        $problems.Add("flutter test 报告失败，退出码 $($test.ExitCode)，看 build/check/test.log")
    }

    $issues = @(Read-Issues)
    $errorCount = @($issues | Where-Object Severity -eq 'error').Count
    $hints = @($issues | Where-Object { $_.Severity -ne 'error' -and -not $_.Ignored })
    # The total goes to the error output.
    $summary = @(Read-Lines "$logs/analyze.log") + @(Read-Lines "$logs/analyze.err.log") -join "`n"
    $reported = if ($summary -match '(\d+) issues? found') { [int]$Matches[1] } elseif ($summary -match 'No issues found') { 0 } else { -1 }
    $groups = @($hints | Group-Object Key)
    if ($reported -ne $issues.Count) {
        $problems.Add("静态检查没有跑完，或者输出格式变了，看 build/check/analyze.log 和 analyze.err.log")
    } elseif ($UpdateBaseline) {
        [IO.File]::WriteAllLines($baselineFile, [string[]]@($groups | ForEach-Object { "$($_.Count) $($_.Name)" } | Sort-Object { $_.Split(' ', 2)[1] }), $utf8)
        Write-Host '已经把现在的提示存成新的基准。'
    }
    foreach ($issue in $issues | Where-Object Severity -eq 'error') { $problems.Add("静态检查错误：$($issue.Text)") }
    if ($analyze.ExitCode -ne 0 -and $errorCount -eq 0) { $problems.Add("flutter analyze 报告失败，退出码 $($analyze.ExitCode)") }

    $baseline = @{}; $allowedHints = 0
    foreach ($line in Read-Lines $baselineFile) {
        $count, $key = $line.Split(' ', 2)
        $baseline[$key] = [int]$count
        $allowedHints += [int]$count
    }
    if ($reported -eq $issues.Count -and $hints.Count -gt $allowedHints) {
        $problems.Add("静态检查的提示比基准多：$($hints.Count) 条，基准 $allowedHints 条")
        foreach ($group in $groups | Where-Object { $_.Count -gt [int]$baseline[$_.Name] }) {
            Write-Host "`n[提示变多] $($group.Name)：$($group.Count) 条，基准 $([int]$baseline[$group.Name]) 条"
            $group.Group | ForEach-Object { Write-Host "    $($_.Text)" }
        }
    }

    Write-Host "`n========== 机器关 =========="
    Write-Host "测试：通过 $($tests.Passed.Count)，失败 $($tests.Failed.Count)，跳过 $($tests.Skipped.Count)（其中允许的 $($tests.Skipped.Count - $badSkips.Count)）"
    foreach ($skipped in $tests.Skipped | Where-Object { $allowedSkips -contains $_.Name }) { Write-Host "  允许跳过：$($skipped.Name)" }
    Write-Host "静态检查：错误 $errorCount，提示 $($hints.Count)（基准 $allowedHints）"
    foreach ($problem in $problems) { Write-Host "  没过：$problem" }
    Write-Host "结果：$(if ($problems.Count) { '没过' } else { '过' })"
} finally {
    $env:PATH = $oldPath
    [Console]::OutputEncoding = $oldEncoding
}
exit [int]($problems.Count -gt 0)
