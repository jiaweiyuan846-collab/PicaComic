# Starts the built Windows app once and fails if it ends within 20 seconds.
# Only for a computer without app data: a start would open the real library.
$ErrorActionPreference = 'Stop'
$exe = "$(Split-Path $PSScriptRoot)/build/windows/x64/runner/Release/pica_comic.exe"
$data = "$env:APPDATA/com.github.pacalini/pica_comic"
if (Test-Path $data) { throw 'There is app data on this computer, the app is not started.' }

$app = Start-Process $exe -WorkingDirectory (Split-Path $exe) -PassThru
$null = $app.Handle
if ($app.WaitForExit(20000)) {
    throw ('The app ended by itself after {0:n1} s, exit code 0x{1:X8}.' -f ($app.ExitTime - $app.StartTime).TotalSeconds, $app.ExitCode)
}
$app.Refresh()
"Still running after 20 s. Window: $($app.MainWindowHandle -ne 0) '$($app.MainWindowTitle)', responding: $($app.Responding)"
$remote = @(Get-NetTCPConnection -OwningProcess $app.Id -State Established -ErrorAction SilentlyContinue |
    Where-Object RemoteAddress -notin '127.0.0.1', '::1')
"Connections to other computers: $($remote.Count)"
$app.Kill()
$app.WaitForExit()
# The app catches errors of the start and only writes them down.
if (Test-Path "$data/log.txt") { 'Log of the app:'; Get-Content "$data/log.txt" -TotalCount 60 }
