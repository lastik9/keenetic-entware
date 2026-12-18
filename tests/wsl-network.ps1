# Run with powershell -NoProfile -File tests/wsl-network.ps1. No WSL, admin or USB needed.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
function Check($condition, $name) {
  if (-not $condition) { throw "FAIL: $name" }
  Write-Host "PASS: $name"
}
$blocks = foreach ($file in 'prepare.ps1','backup.ps1') {
  $errors = $null
  $path = Join-Path $root $file
  $ast = [Management.Automation.Language.Parser]::ParseFile($path,[ref]$null,[ref]$errors)
  Check (!$errors) "$file syntax $errors"
  $block = [regex]::Match($ast.Extent.Text,'(?s)# BEGIN WSL diagnostics.*?# END WSL diagnostics').Value
  Check ($block.Length -gt 0) "$file diagnostics"
  $block
}
Check ($blocks[0] -ceq $blocks[1]) 'standalone launchers have the same diagnostic code'
. ([scriptblock]::Create($blocks[0]))
# Use a child PowerShell as a stub wsl.exe to exercise the real process/pipe handling.
$exe = (Get-Process -Id $PID).Path
$stub = $blocks[0].Replace('"wsl.exe"', '$exe')
. ([scriptblock]::Create($stub))
$r = Invoke-WslProbe '' 10 '-NoProfile -NonInteractive -Command "[Console]::Error.WriteLine(123); Write-Output ok; exit 28"'
Check ($r.Code -eq 28 -and $r.Detail -eq '123' -and $r.Text -eq 'ok') 'separate exit, stderr and stdout'
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('[Console]::Write([Console]::In.ReadToEnd())'))
$r = Invoke-WslProbe 'echo wsl_ok' 10 "-NoProfile -NonInteractive -EncodedCommand $encoded"
Check ($r.Completed -and $r.Code -eq 0 -and $r.Text -eq 'echo wsl_ok') 'script delivered via stdin'
$r = Invoke-WslProbe '' 1 '-NoProfile -NonInteractive -Command "Start-Sleep 30"'
Check ($r.Code -eq -1 -and $r.Detail -match 'не ответил') 'hung child process'
$exe = Join-Path $root 'nonexistent-wsl-for-test.exe'
$r = Invoke-WslProbe ''
Check ($r.Code -eq -1 -and $r.Detail) 'missing executable'

function Info($m) { $log.Add($m) }
function Ok($m) { $log.Add($m) }
function Warn($m) { $log.Add($m) }
function Die($m) { throw "STOP $m" }
function Read-Host($prompt) { $log.Add($prompt); return $answers.Dequeue() }
function Result($code,$text='',$detail='') { [pscustomobject]@{Code=$code; Text=$text; Detail=$detail} }
function Invoke-WslProbe($Command) {
  $calls.Add($Command)
  if ($Command -like '*getent*') { return $dnsQueue.Dequeue() }
  if ($Command -like '*curl*') { return $webQueue.Dequeue() }
  if ($Command -like '*nameserver*' -and $Command -like 'grep*') { return Result 0 'nameserver 1.1.1.1' }
  if ($Command -like '*ping*') { return Result 1 }
  if ($Command -like '*keenetic-dns-backup*') { return Result 0 }
  if ($Command -like 'command -v*') { return Result 0 ((1..8) -join "`n") }
  throw "unexpected command: $Command"
}
$Distro='Ubuntu'
$good = Result 0 "198.19.1.1 STREAM example`n198.19.1.1 DGRAM example"
$timeout = Result 124
$okWeb = Result 0 '200'
$badWeb = Result 28 '000' 'Resolving timed out'
function Scenario($name,$dnsResults,$webResults,$inputList,$expect,$stops=$false,$keep=$false,$dry=$false,$changes=0) {
  $script:TemporaryDns = $false
  $KeepWslDns=$keep
  $DryRun=$dry
  $dnsQueue = New-Object Collections.Queue
  $webQueue = New-Object Collections.Queue
  $answers = New-Object Collections.Queue
  foreach ($x in $dnsResults) { $dnsQueue.Enqueue($x) }
  foreach ($x in $webResults) { $webQueue.Enqueue($x) }
  foreach ($x in $inputList) { $answers.Enqueue($x) }
  $calls = New-Object 'Collections.Generic.List[string]'
  $log = New-Object 'Collections.Generic.List[string]'
  $stopped=$false
  try { Ensure-WslNet 'github.com' }
  catch { if ($_ -notlike 'STOP *') { throw }; $stopped=$true }
  finally { Restore-WslDns }
  $messages=$log -join ' '
  $writes=@($calls | Where-Object { $_ -like '*keenetic-dns-backup*' }).Count
  Check ($stopped -eq $stops -and $messages -match $expect -and $writes -eq $changes -and
    !$answers.Count -and !$dnsQueue.Count -and !$webQueue.Count -and !$script:TemporaryDns) "$name"
}
Scenario 'normal' (Result 0 '192.0.2.1 STREAM example') $okWeb @() 'HTTPS доступен'
Scenario 'working Fake-IP' $good $okWeb @() 'Fake-IP'
Scenario 'proxy resolves remotely' $timeout $okWeb @() 'HTTPS доступен'
Scenario 'DNS timeout then retry' @($timeout,$good) @($badWeb,$okWeb) '1' 'тайм-аут 10 с'
Scenario 'empty result, no consent' @((Result 0),(Result 0)) @($badWeb,$badWeb) @('2','n','0') 'нет адреса' -stops $true
Scenario 'KeepWslDns' $timeout $badWeb '2' 'nameserver' -stops $true -keep $true
Scenario 'dry run' $timeout $badWeb @() 'DRY-RUN' -dry $true
Scenario 'temporary DNS and restore' @($timeout,$good) @($badWeb,$okWeb) @('2','y') 'восстановлен' -changes 2
Scenario 'failed fix restores immediately' @($timeout,$timeout) @($badWeb,$badWeb) @('2','y','0') 'восстановлен' -stops $true -changes 2
Scenario 'WSL launch failure' (Result -1 '' 'launch error') @() '0' 'launch error' -stops $true
Scenario 'curl errors even with ok output' $good (Result 7 'ok') '0' 'TCP' -stops $true
Scenario 'curl exit code wins over HTTP 200' $good (Result 28 '200') '0' 'тайм-аут' -stops $true
Scenario 'curl zero exit with no output' $good (Result 0) '0' 'ошибка запроса' -stops $true
Scenario 'proxy failure' $good (Result 5) '0' 'DNS прокси' -stops $true
Scenario 'WSL hangs during HTTPS' $good (Result -1 '' 'hung HTTPS') '0' 'hung HTTPS' -stops $true
Scenario 'HTTP failure' $good (Result 22 '403') '0' 'HTTP 403' -stops $true
Scenario 'TLS failure' $good (Result 60) '0' 'сертификат TLS' -stops $true
Scenario 'missing curl' $good (Result 127 '' 'curl: missing') @() 'не установлен'
$tools = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Ensure-WslTools'},$true)
. ([scriptblock]::Create($tools.Extent.Text))
$calls = New-Object 'Collections.Generic.List[string]'
$log = New-Object 'Collections.Generic.List[string]'
Ensure-WslTools
Check ($calls.Count -eq 1) 'backup offline with tools installed'
