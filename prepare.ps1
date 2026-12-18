<#
================================================================================
 prepare.ps1 - prepare a USB flash drive for Entware (Keenetic routers), Windows
================================================================================

 What it does:
   Orchestrates flash preparation via WSL2. It does NOT partition anything itself
   - it brings the USB disk into WSL and runs prepare-linux.sh there (the same
   script used for native Linux). Single source of truth = prepare-linux.sh.

 Disk passthrough path (auto-detected):
   - USB flash drives (removable), ANY Windows : usbipd-win + attach --auto-attach
     wsl --mount --bare does NOT work with removable media on any Windows -
     it fails with Wsl/Service/AttachDisk/MountDisk/HCS/0x8007000f
     (ERROR_INVALID_DRIVE). Verified on live Win11 build 26200, two flash drives.
   - Non-removable disks, Windows 11 : native wsl --mount --bare \\.\PHYSICALDRIVE<N>

 Requirements: Windows 10/11 x64, internet, administrator rights
               (the script self-elevates via UAC), virtualization enabled in BIOS.

 Run:  right-click -> "Run with PowerShell"
       or:  powershell -ExecutionPolicy Bypass -File .\prepare.ps1
       dry run (nothing is written to the disk):
            powershell -ExecutionPolicy Bypass -File .\prepare.ps1 -DryRun

 WARNING: the selected flash drive will be COMPLETELY WIPED.
================================================================================
#>

[CmdletBinding()]
param(
  [string]$Arch = "",          # mipsel|mips|aarch64 - if empty, we ask
  [string]$LinuxScript = "",   # path to prepare-linux.sh; if empty - beside or from git
  [switch]$DryRun,             # pass DRY_RUN=1 - nothing is written to the disk
  [switch]$KeepWslDns          # do not touch WSL DNS even if there is no internet
)

$ErrorActionPreference = "Stop"
$env:WSL_UTF8 = "1"   # make wsl.exe emit UTF-8, otherwise -l/--version come with null bytes
# Вывод WSL/bash — UTF-8; без этого русский текст в консоли идёт кракозябрами.
# ВАЖНО: запускать скрипт БЕЗ '| Tee-Object' — пайп во внешний powershell перекодирует
# байты второй раз и ломает вывод. Нужен лог — используй Start-Transcript.
try {
  [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
  $OutputEncoding = [System.Text.UTF8Encoding]::new()
} catch { }
$RepoRaw = "https://raw.githubusercontent.com/lastik9/keenetic-entware/main/prepare-linux.sh"
$Distro  = "Ubuntu"
$TmpDir  = "C:\Temp"           # latin path - bypass cyrillic in the user name

# ---------------------------------------------------------------- output
function Info($m){ Write-Host "[i] $m" -ForegroundColor Cyan }
function Ok  ($m){ Write-Host "[v] $m" -ForegroundColor Green }
function Warn($m){ Write-Host "[!] $m" -ForegroundColor Yellow }
function Die ($m){ Write-Host "[x] $m" -ForegroundColor Red; Read-Host "Enter для выхода"; exit 1 }

# usbipd пишет info/warning в stderr; под ErrorActionPreference=Stop это роняет скрипт.
# Хелпер запускает usbipd.exe (именно .exe, иначе рекурсия на саму функцию),
# сливая stderr в stdout и не считая это ошибкой.
function Invoke-Usbipd {
  $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
  try { & usbipd.exe @args 2>&1 | ForEach-Object { Write-Host $_ } }
  finally { $ErrorActionPreference = $old }
}

# ---------------------------------------------------------------- 0. admin + UAC
function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
}
if (-not (Test-Admin)) {
  Info "Требуются права администратора - перезапускаюсь через UAC..."
  $argList = @("-ExecutionPolicy","Bypass","-File","`"$PSCommandPath`"")
  if ($Arch)         { $argList += @("-Arch",$Arch) }
  if ($LinuxScript)  { $argList += @("-LinuxScript","`"$LinuxScript`"") }
  if ($KeepWslDns)   { $argList += "-KeepWslDns" }
  if ($DryRun)       { $argList += "-DryRun" }
  Start-Process powershell -Verb RunAs -ArgumentList $argList
  exit
}

Write-Host ""
Write-Host "=== Подготовка флешки под Entware (Keenetic) - Windows/WSL ===" -ForegroundColor White
Write-Host ""

# ---------------------------------------------------------------- Windows version
$win = [System.Environment]::OSVersion.Version
$IsWin11 = ($win.Build -ge 22000)
# Для СЪЁМНЫХ носителей путь всегда usbipd (wsl --mount их не принимает ни на
# Win10, ни на Win11) - поэтому здесь не обещаем wsl --mount заранее.
$winName = if ($IsWin11) { "11" } else { "10" }
Info "Windows $winName (build $($win.Build)) - флешку пробрасываю через usbipd"

# ---------------------------------------------------------------- 1. WSL2 + Ubuntu
function Ensure-Wsl {
  # --- Быстрый путь: движок WSL уже рабочий? Тогда НИЧЕГО не трогаем (не регрессируем
  # уже-настроенные Win10/11, где WSL стоит). ВНИМАНИЕ: на чистой системе wsl.exe - это
  # inbox-ЗАГЛУШКА в System32: 'Get-Command wsl.exe' её находит, но движка нет, а
  # 'wsl --version' на ней возвращает НЕ ноль. Поэтому наличие wsl.exe ничего не значит.
  $engineOk = (Get-WslInfo "--version").Code -eq 0

  if (-not $engineOk) {
    # Движок не отвечает. Отличить "заглушка/компонентов нет" от "компоненты есть, ядро
    # не доустановлено" можно ТОЛЬКО по состоянию компонентов Windows (не по wsl.exe).
    $featNames = @("Microsoft-Windows-Subsystem-Linux","VirtualMachinePlatform")
    $needEnable = @()
    foreach ($f in $featNames) {
      $st = $null
      try { $st = (Get-WindowsOptionalFeature -Online -FeatureName $f -ErrorAction Stop).State } catch { }
      if ($st -ne "Enabled") { $needEnable += $f }
    }

    if ($needEnable.Count -gt 0) {
      # Находка #1: компонентов нет. НЕ идём в 'wsl --update' (на заглушке он печатает
      # справку) и НЕ дёргаем 'wsl --install' (Находка #2: роняет CBS в COMException) -
      # включаем компоненты Windows напрямую и просим ОБЯЗАТЕЛЬНЫЙ ребут.
      Warn "Движок WSL не установлен (компоненты выключены: $($needEnable -join ', '))."
      Info "Включаю компоненты Windows (Enable-WindowsOptionalFeature)..."
      foreach ($f in $needEnable) {
        try {
          $null = Enable-WindowsOptionalFeature -Online -FeatureName $f -All -NoRestart -ErrorAction Stop
          Ok "  включено: $f"
        } catch {
          # COMException 'Не удаётся прочитать параметр реестра' = CBS в несогласованном
          # состоянии (обычно после оборванного 'wsl --install'). Лечится ребутом + DISM.
          Warn "Не удалось включить '$f': $($_.Exception.Message)"
          Write-Host "    Обслуживание Windows (CBS) в несогласованном состоянии. Сделай и запусти prepare.bat снова:" -ForegroundColor Cyan
          Write-Host "      1) перезагрузи компьютер;" -ForegroundColor Cyan
          Write-Host "      2) в PowerShell (админ): DISM /Online /Cleanup-Image /RestoreHealth" -ForegroundColor Cyan
          Die "Компонент '$f' не включился - нужен ребут + DISM."
        }
      }
      Write-Host ""
      Warn "Компоненты WSL включены - нужен ОБЯЗАТЕЛЬНЫЙ перезапуск Windows."
      Write-Host "    ПЕРЕЗАГРУЗИ компьютер и запусти prepare.bat снова." -ForegroundColor Cyan
      Write-Host "    (после ребута ядро WSL2 доустановится на шаге 'wsl --update')" -ForegroundColor Cyan
      Die "Перезагрузка после включения компонентов WSL."
    }

    # Компоненты включены, но ядро/движок не готовы - ВОТ здесь 'wsl --update' легитимен
    # (в отличие от чистой заглушки, где он просто печатал справку).
    Warn "Компоненты WSL включены, ядро не готово. Обновляю (wsl --update)..."
    wsl.exe --update | Out-Host
    if ((Get-WslInfo "--version").Code -ne 0) {
      Write-Host ""
      Warn "После 'wsl --update' движок ещё не отвечает - обычно помогает перезапуск."
      Write-Host "    ПЕРЕЗАГРУЗИ компьютер и запусти prepare.bat снова." -ForegroundColor Cyan
      Die "Нужна перезагрузка после установки ядра WSL."
    }
  }

  # is our distro installed
  $list = Get-WslInfo "-l -q"
  if ($list.Code -ne 0) { Die "Не удалось получить список WSL. $($list.Detail) $($list.Text)" }
  $installed = ($list.Text -split "\r?\n" | ForEach-Object { $_.Trim() }) -contains $Distro
  if (-not $installed) {
    Info "Ставлю $Distro (через --web-download, минуя Store)..."
    # --web-download: on Win10 the Store download often hangs at 0%
    wsl.exe --install -d $Distro --web-download | Out-Host
    Warn "Если открылось окно настройки Ubuntu (логин/пароль) - заверши его, потом снова запусти prepare.ps1."
    Info "Если WSL попросил перезагрузку - перезагрузись и запусти prepare.ps1 заново."
    Read-Host "Когда Ubuntu настроена и готова - нажми Enter, чтобы продолжить"
  }

  # final probe that the distro responds
  Assert-WslReady
}

# keep WSL alive (background sleep) so usbipd/attach doesn't lose the VM
# usbipd на отказе говорит прямо: "There is no WSL 2 distribution running; keep a
# command prompt to a WSL 2 distribution open to leave it running."
# ВАЖНО: разовый 'wsl -- <cmd>' (функция Wsl ниже) дистрибутив НЕ удерживает -
# поднимает и гасит через несколько секунд. Держит только процесс ниже.
$script:WslKeepAlive = $null

# Дистрибутив реально числится запущенным? ($env:WSL_UTF8=1 задан выше - вывод чистый)
function Test-WslRunning {
  $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
  $running = @()
  try {
    $running = (& wsl.exe -l --running -q 2>$null | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
  } catch { $running = @() } finally { $ErrorActionPreference = $old }
  return [bool]($running -contains $Distro)
}

function Start-WslKeepAlive {
  $script:WslKeepAlive = Start-Process wsl -PassThru -WindowStyle Hidden `
    -ArgumentList "-d",$Distro,"-u","root","--","sleep","1800"
}

# Проверять ПЕРЕД каждой попыткой attach. Держатель мог не стартовать, умереть,
# попасть под чужой 'wsl --shutdown' или досидеть свой sleep, пока пользователь
# отвечал на промпты (архитектура/выбор диска/YES идут ДО attach).
function Assert-WslKeepAlive {
  $procAlive = ($null -ne $script:WslKeepAlive) -and (-not $script:WslKeepAlive.HasExited)
  if ($procAlive -and (Test-WslRunning)) { return }

  if (-not $procAlive) { Warn "Держатель WSL не запущен (процесс вышел) - поднимаю заново." }
  else { Warn "Держатель WSL жив как процесс, но $Distro не числится запущенным - поднимаю заново." }

  Stop-WslKeepAlive
  Start-WslKeepAlive
  Start-Sleep -Seconds 2
  if (-not (Test-WslRunning)) {
    Die "Не удалось удержать $Distro запущенным - usbipd attach не к чему цеплять. Проверь вручную: wsl -l --running"
  }
  Ok "Держатель WSL поднят, $Distro запущен."
}

function Stop-WslKeepAlive {
  if ($script:WslKeepAlive -and -not $script:WslKeepAlive.HasExited) {
    Stop-Process -Id $script:WslKeepAlive.Id -Force -ErrorAction SilentlyContinue
  }
  $script:WslKeepAlive = $null
}

# run a bash string in WSL, return stdout
function Wsl([string]$cmd) { wsl.exe -d $Distro -u root -- bash -c $cmd }

# BEGIN WSL diagnostics (identical in both standalone launchers, checked by tests)
function Invoke-WslProbe([string]$Command, [int]$Seconds = 15, [string]$Options = "") {
  # No PowerShell pipeline: keep stderr and the actual process exit code separate.
  $p = New-Object System.Diagnostics.Process
  $si = $p.StartInfo
  $si.FileName = "wsl.exe"
  $si.Arguments = if ($Options) { $Options } else { "-d $Distro -u root --exec bash -s" }
  $si.UseShellExecute = $false
  $si.CreateNoWindow = $true
  $si.RedirectStandardInput = $true
  $si.RedirectStandardOutput = $true
  $si.RedirectStandardError = $true
  $si.StandardOutputEncoding = $si.StandardErrorEncoding = [Text.Encoding]::UTF8
  $r = [pscustomobject]@{ Code = -1; Text = ""; Detail = ""; Completed = $false }
  try {
    if (-not $p.Start()) { throw "wsl.exe не запущен" }
    $stdout = $p.StandardOutput.ReadToEndAsync()
    $stderr = $p.StandardError.ReadToEndAsync()
    if ($Command) {
      $bytes = [Text.Encoding]::UTF8.GetBytes(($Command -replace "`r","") + "`n")
      $p.StandardInput.BaseStream.Write($bytes,0,$bytes.Length)
    }
    $p.StandardInput.Close()
    if (-not $p.WaitForExit($Seconds * 1000)) {
      $p.Kill()
      throw "wsl.exe не ответил за $Seconds с."
    }
    if (-not ($stdout.Wait(1000) -and $stderr.Wait(1000))) { throw "Нет ответа от потоков wsl.exe." }
    $r.Text = ($stdout.Result -replace "`0","").Trim()
    $r.Detail = ($stderr.Result -replace "`0","").Trim()
    $r.Code = $p.ExitCode
    $r.Completed = $true
  } catch { $r.Detail = $_.Exception.Message }
  finally { $p.Dispose() }
  return $r
}

function Get-WslInfo([string]$Options) {
  $r = Invoke-WslProbe "" 20 $Options
  if (-not $r.Completed) { Die "WSL ($Options): $($r.Detail) Разметка не начата." }
  return $r
}

function Assert-WslReady {
  Info "Проверяю запуск $Distro в WSL (до 30 с)..."
  $r = Invoke-WslProbe 'echo wsl_ok' 30
  if ($r.Code -ne 0 -or $r.Text -ne "wsl_ok") {
    Die "WSL не запустил команду в $Distro (код $($r.Code)). $($r.Detail) $($r.Text) Разметка не начата."
  }
  Ok "$Distro готов."
}

# Keep the original file (including a symlink) and identify our own replacement
# by inode. Never overwrite another run's backup or a later resolver change.
$script:TemporaryDns = $false
function Enable-TemporaryDns {
  if ($KeepWslDns -or $DryRun -or $script:TemporaryDns) { return }
  Warn "Все процессы в $Distro временно будут использовать 1.1.1.1 и 77.88.8.8. Внутренние имена могут перестать работать."
  if ((Read-Host "Применить до выхода из скрипта? [y/N]") -ne "y") { return }
  $r = Invoke-WslProbe @'
set -eu
cd /etc
d=keenetic-dns-backup
mkdir -m 700 "$d" || exit 1
trap 'rm -f "$d/original" "$d/temp" "$d/next"; rmdir "$d"' EXIT
cp -a -- resolv.conf "$d/original"
printf 'nameserver 1.1.1.1\nnameserver 77.88.8.8\n' > "$d/temp"
chmod 644 "$d/temp"
ln "$d/temp" "$d/next"
trap - EXIT
mv -Tf "$d/next" resolv.conf
'@
  if ($r.Code -ne 0) {
    Die "Не удалось подтвердить смену DNS. Проверь /etc/keenetic-dns-backup и /etc/resolv.conf. $($r.Detail)"
  }
  $script:TemporaryDns = $true
  Info "Временный DNS включён. Копия /etc/resolv.conf в /etc/keenetic-dns-backup/original."
}

function Restore-WslDns {
  if (-not $script:TemporaryDns) { return }
  $r = Invoke-WslProbe @'
set -eu
cd /etc
d=keenetic-dns-backup
test ! -L resolv.conf && test resolv.conf -ef "$d/temp" || exit 1
printf 'nameserver 1.1.1.1\nnameserver 77.88.8.8\n' | cmp -s - resolv.conf
mv -Tf "$d/original" resolv.conf
rm "$d/temp"
rmdir "$d"
'@
  if ($r.Code -ne 0) {
    Warn "Проверь DNS вручную. Исходная конфигурация: /etc/keenetic-dns-backup/original. $($r.Detail)"
    return
  }
  Ok "Исходный DNS в $Distro восстановлен."
  $script:TemporaryDns = $false
}

function Show-WslNetwork {
  $cfg = Invoke-WslProbe 'grep -E "^[[:space:]]*nameserver[[:space:]]" /etc/resolv.conf; ip route show default' 5
  Info "DNS и маршрут WSL: $($cfg.Text) $($cfg.Detail)"
  $ping = Invoke-WslProbe 'timeout 4s ping -c 1 -W 2 1.1.1.1' 6
  if ($ping.Code -eq 0) { Ok "1.1.1.1 отвечает на ping. Это не проверка DNS." }
  else { Warn "Ping 1.1.1.1 не удался. ICMP может быть заблокирован. $($ping.Detail)" }
  Warn "Проверь VPN, прокси и DNS. Если роутеры подключены каскадом, проверь Tachyon и XKeen на обоих."
}

function Ensure-WslNet([string]$Target) {
  while ($true) {
    Info "Проверяю DNS в WSL для $Target (10 с, запуск WSL до 15 с)..."
    $dns = Invoke-WslProbe "timeout -k 2s 10s getent ahosts $Target"
    $dnsOk = $dns.Code -eq 0 -and $dns.Text -match '(?m)^([0-9a-fA-F:.]+)\s'
    $canFix = $false
    $web = $null
    if ($dns.Code -notin 0,1,2,3,124,137) {
      Warn "Ошибка запуска проверки WSL (код $($dns.Code)). $($dns.Detail) $($dns.Text)"
    } else {
      if ($dnsOk) {
        Ok "DNS: $Target -> $($Matches[1])"
        if ($dns.Text -match '(?m)^198\.(18|19)\.') { Info "Возможен Fake-IP прокси. Проверяю доступ по HTTPS." }
      } else {
        $reason = if ($dns.Code -in 124,137) { "тайм-аут 10 с" } else { "нет адреса" }
        Warn "DNS: $Target - $reason (код $($dns.Code)). $($dns.Detail)"
      }
      # An HTTPS proxy may resolve the name itself, even when getent failed.
      Info "Проверяю HTTPS https://$Target/ (до 10 с)..."
      $web = Invoke-WslProbe "timeout -k 1s 12s curl -q -fsSL --connect-timeout 5 --max-time 10 -o /dev/null -w '%{http_code}' https://$Target/"
      if ($web.Code -eq 0 -and $web.Text -match '^2\d\d$') {
        Ok "HTTPS доступен (HTTP $($web.Text))."
        return
      }
      if ($web.Code -eq 127 -and $dnsOk -and $web.Detail -match 'curl') {
        Warn "curl пока не установлен. Доступ проверится при загрузке зависимостей."
        return
      }
      $reason = switch ($web.Code) {
        5 { "DNS прокси" }
        6 { "DNS" }
        7 { "TCP: соединение не установлено" }
        22 { "ошибка HTTP" }
        28 { "тайм-аут" }
        35 { "TLS" }
        60 { "сертификат TLS" }
        124 { "тайм-аут" }
        -1 { "запуск или выполнение WSL" }
        default { "ошибка запроса" }
      }
      Warn "HTTPS: $reason (код $($web.Code), HTTP $($web.Text)). $($web.Detail)"
      $canFix = $web.Code -eq 6 -or (-not $dnsOk -and $web.Code -in 28,124,127)
      if ($web.Code -ge 0) { Show-WslNetwork }
    }
    Info "Выбор и разметка USB-накопителя ещё не начались."
    if ($script:TemporaryDns) {
      Restore-WslDns
      if ($script:TemporaryDns) { Die "Не удалось восстановить исходный DNS. Проверь настройки $Distro." }
      $canFix = $false
    }
    if ($DryRun -and $null -ne $web -and $web.Code -ge 0) {
      Warn "DRY-RUN: продолжаю без подтверждения сети и без изменения DNS."
      return
    }
    $canFix = $canFix -and -not $KeepWslDns -and -not $DryRun
    Info "1 - повторить проверку"
    if ($canFix) { Info "2 - временно сменить DNS в $Distro и повторить проверку" }
    Info "0 - выход"
    $choice = Read-Host "Выбери действие"
    if ($choice -eq "2" -and $canFix) {
      Enable-TemporaryDns
      if (-not $script:TemporaryDns) { Info "DNS оставлен без изменений." }
      continue
    }
    if ($choice -ne "1") { Die "Проверка сети прервана. Накопитель не изменён." }
  }
}
# END WSL diagnostics

# ---------------------------------------------------------------- 3. deliver prepare-linux.sh
function Deliver-Script {
  New-Item -ItemType Directory -Force -Path $TmpDir | Out-Null
  $localCopy = Join-Path $TmpDir "prepare-linux.sh"

  $src = $null
  if ($LinuxScript -and (Test-Path $LinuxScript)) { $src = $LinuxScript }
  else {
    $near = Join-Path $PSScriptRoot "prepare-linux.sh"
    if (Test-Path $near) { $src = $near }
  }

  if ($src) {
    Info "Беру prepare-linux.sh рядом: $src"
    if ((Resolve-Path $src).Path -ne (Resolve-Path -LiteralPath $localCopy -ErrorAction SilentlyContinue).Path) {
      Copy-Item $src $localCopy -Force
    } else {
      Info "Файл уже в $TmpDir - копирование не нужно."
    }
  } else {
    Info "prepare-linux.sh рядом не найден - качаю с гита..."
    try { Invoke-WebRequest -Uri $RepoRaw -OutFile $localCopy -UseBasicParsing }
    catch { Die "Не удалось скачать prepare-linux.sh с $RepoRaw. Положи файл рядом с prepare.ps1 и повтори." }
  }

  # copy into WSL + strip CRLF
  Wsl "cp /mnt/c/Temp/prepare-linux.sh /root/ && sed -i 's/\r`$//' /root/prepare-linux.sh && chmod +x /root/prepare-linux.sh && echo ok" | Out-Null
  Ok "prepare-linux.sh доставлен в WSL."
}

# ---------------------------------------------------------------- 4. choose architecture
function Choose-Arch {
  if ($Arch) {
    if ($Arch -notin @("mipsel","mips","aarch64")) { Die "Неверная -Arch '$Arch' (mipsel|mips|aarch64)." }
    return $Arch
  }
  Write-Host ""
  Write-Host "Архитектура процессора роутера:" -ForegroundColor Cyan
  Write-Host "  1) mipsel  - Giga(KN-1010/1011), Ultra(KN-1810), Extra, Omni, Viva, Giant, Hopper(KN-3810)..."
  Write-Host "  2) mips    - Ultra SE(KN-2510), Giga SE(KN-2410), DSL, Duo, Hopper DSL(KN-3610)..."
  Write-Host "  3) aarch64 - Peak(KN-2710), Ultra(KN-1811), Giga(KN-1012), Hopper(KN-3811/3812)"
  switch (Read-Host "Номер (1/2/3)") {
    "1" { return "mipsel" }
    "2" { return "mips" }
    "3" { return "aarch64" }
    default { Die "Некорректный выбор архитектуры." }
  }
}

# ---------------------------------------------------------------- 5. choose flash drive (Windows)
function Choose-UsbDisk {
  $disks = Get-Disk | Where-Object { $_.BusType -eq "USB" -and $_.Size -gt 0 }
  if (-not $disks) { Die "USB-накопители не найдены. Вставь флешку и повтори." }

  Write-Host ""
  Write-Host "Найденные USB-накопители:" -ForegroundColor Cyan
  $i = 1; $map = @{}
  foreach ($d in $disks) {
    $gb = [math]::Round($d.Size/1GB,1)
    Write-Host ("  {0}) Disk {1} - {2} - {3} GB" -f $i,$d.Number,$d.FriendlyName,$gb) -ForegroundColor Green
    $map[$i] = $d; $i++
  }
  Write-Host ""
  $sel = Read-Host "Номер флешки для подготовки (или q)"
  if ($sel -eq "q") { exit 0 }
  if ($sel -notmatch '^\d+$') { Die "Некорректный выбор." }
  $disk = $map[[int]$sel]
  if (-not $disk) { Die "Некорректный выбор." }

  # safety: not a system/boot disk
  if ($disk.IsBoot -or $disk.IsSystem) { Die "Выбран системный/загрузочный диск. Отказ." }
  $gb = [math]::Round($disk.Size/1GB,1)
  Warn "Диск $($disk.Number) ($($disk.FriendlyName), $gb GB) будет ПОЛНОСТЬЮ СТЁРТ."
  # -cne, а НЕ -ne: обычный -ne в PowerShell регистронезависим, и 'yes' проходило бы.
  $c = Read-Host "Введи 'YES' (заглавными) для подтверждения"
  if ($c -cne "YES") { Die "Не подтверждено. Отмена." }
  return $disk
}

# ---------------------------------------------------------------- 6a. passthrough: Win11 (mount)
# ВАЖНО: вывод wsl.exe нельзя оставлять "голым" — он утечёт в возвращаемое значение
# функции, и вместо $false вернётся массив (истинный!), из-за чего fallback на usbipd
# не сработает. Весь вывод ловим в переменную и печатаем через Write-Host.
function Attach-Win11([int]$diskNumber) {
  # Проверено на живой Win11 (build 26200, 15.07.2026): для СЪЁМНЫХ USB-флешек
  # wsl --mount --bare стабильно падает с Wsl/Service/AttachDisk/MountDisk/HCS/0x8007000f
  # (ERROR_INVALID_DRIVE). Нативный путь пригоден лишь для нес'ёмных дисков —
  # для флешек сразу идём в usbipd, не тратя время на заведомо провальную попытку.
  $removable = $false
  try {
    $dd = Get-CimInstance Win32_DiskDrive -ErrorAction Stop | Where-Object { $_.Index -eq $diskNumber }
    if ($dd -and $dd.MediaType -match 'Removable') { $removable = $true }
  } catch { }
  if ($removable) {
    Info "Съёмный USB-накопитель: wsl --mount для таких не работает (0x8007000f) - иду через usbipd."
    return $false
  }

  $path = "\\.\PHYSICALDRIVE$diskNumber"
  Info "Пробрасываю $path в WSL (wsl --mount --bare)..."
  $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
  $out = ""; $rc = 1
  try {
    $out = (& wsl.exe --mount --bare $path 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $rc = $LASTEXITCODE
  } finally { $ErrorActionPreference = $old }
  if ($out) { Write-Host $out }
  if ($rc -ne 0) {
    Warn "wsl --mount не сработал (код $rc) - пробую usbipd (как на Win10)..."
    return $false
  }
  Start-Sleep -Seconds 2
  return $true
}

# ---------------------------------------------------------------- 6b. passthrough: usbipd
function Ensure-Usbipd {
  if (-not (Get-Command usbipd -ErrorAction SilentlyContinue)) {
    $haveWinget = [bool](Get-Command winget -ErrorAction SilentlyContinue)
    if ($haveWinget) {
      Info "Ставлю usbipd-win (winget)..."
      try { winget install --exact --id dorssel.usbipd-win --accept-source-agreements --accept-package-agreements | Out-Host }
      catch { Warn "winget не смог поставить usbipd: $($_.Exception.Message). Пробую прямой MSI." }
    } else {
      Warn "winget отсутствует (обычно на чистой Win10) - ставлю usbipd из MSI напрямую."
    }
    # Находка #3: на чистой Win10 winget нет (App Installer не предустановлен).
    # Фолбэк/основной путь - MSI с GitHub releases + msiexec.
    if (-not (Get-Command usbipd -ErrorAction SilentlyContinue)) {
      $arch = if ($env:PROCESSOR_ARCHITECTURE -match 'ARM64') { "arm64" } else { "x64" }
      $ver  = "5.3.0"   # проверено живьём; latest usbipd-win на момент правки
      $msiName = "usbipd-win_${ver}_${arch}.msi"
      $msiUrl  = "https://github.com/dorssel/usbipd-win/releases/download/v$ver/$msiName"
      if (-not (Test-Path $TmpDir)) { New-Item -ItemType Directory -Path $TmpDir -Force | Out-Null }
      $msiPath = Join-Path $TmpDir $msiName
      Info "Скачиваю $msiName с GitHub..."
      try {
        $prev = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -Uri $msiUrl -OutFile $msiPath -UseBasicParsing
        $ProgressPreference = $prev
      } catch { Die "Не удалось скачать usbipd MSI ($msiUrl): $($_.Exception.Message)" }
      Info "Устанавливаю usbipd (msiexec /qn)..."
      $mp = Start-Process msiexec.exe -Wait -PassThru -ArgumentList "/i `"$msiPath`" /qn /norestart"
      if ($mp.ExitCode -ne 0 -and $mp.ExitCode -ne 3010) {
        Die "msiexec вернул код $($mp.ExitCode) при установке usbipd. Поставь вручную из $msiUrl и повтори."
      }
      # PATH для usbipd применяется только к НОВЫМ процессам - подхватываем машинный+
      # пользовательский PATH, чтобы Get-Command увидел usbipd без перезапуска консоли.
      $env:Path = [Environment]::GetEnvironmentVariable("Path","Machine") + ";" + [Environment]::GetEnvironmentVariable("Path","User")
    }
    if (-not (Get-Command usbipd -ErrorAction SilentlyContinue)) {
      Die "usbipd установлен, но не виден в PATH. Перезапусти PowerShell и запусти prepare.ps1 снова."
    }
  }
  # служба usbipd бывает не запущена (в т.ч. после установки/перезагрузки)
  $svc = Get-Service usbipd -ErrorAction SilentlyContinue
  if ($svc -and $svc.Status -ne "Running") {
    Info "Запускаю службу usbipd..."
    try { Start-Service usbipd } catch { Warn "Не смог запустить службу usbipd: $_" }
    Start-Sleep -Seconds 1
    $svc = Get-Service usbipd -ErrorAction SilentlyContinue
  }
  # Свежеустановленный usbipd не работает до перезагрузки ("The service is currently not
  # running; a reboot should fix that"). Без этой проверки скрипт молотит 5 бесполезных
  # ретраев attach и падает по таймауту с невнятной ошибкой. Проверено на Win11 15.07.2026.
  if (-not $svc -or $svc.Status -ne "Running") {
    Write-Host ""
    Warn "Служба usbipd установлена, но не запущена - так бывает сразу после её установки."
    Write-Host "    ПЕРЕЗАГРУЗИ компьютер и запусти prepare.ps1 снова." -ForegroundColor Cyan
    Die "Нужна перезагрузка после установки usbipd."
  }
}

# ---- Фаервол: порт 3240 (usbipd) для WSL ---------------------------------------
# usbipd-win при установке сам заводит правило фаервола, но с областью
# RemoteAddress=LocalSubnet. На части машин (замер: чистая Win10 build 19045,
# NAT-подсеть WSL 172.21.48.0/20, 30.07.2026) эта область НЕ покрывает подсеть WSL:
# соединение WSL->хост:3240 режется, usbipd пишет 'A firewall appears to be blocking
# the connection' / 'tcp connect', attach падает, и цикл attach впустую жжёт все 40
# попыток. Правило LocalSubnet при этом включено — оно просто не той области.
# Поэтому ДО attach проверяем связь по факту (зонд /dev/tcp) и, если закрыто,
# ПРЕДЛАГАЕМ добавить правило под приватный диапазон WSL. Молча фаервол хоста не
# трогаем — находим и спрашиваем (та же логика, что с прочими правками чужой машины).
$script:UsbipFwRuleName = "usbipd WSL 3240 (auto)"

# true = порт 3240 доступен из WSL; false = закрыт; $null = зонд не отработал (не знаем).
function Test-UsbipPort($ip) {
  try {
    $r = (Wsl "timeout 3 bash -c 'echo > /dev/tcp/$ip/3240' >/dev/null 2>&1 && echo OPEN || echo BLOCKED" | Out-String).Trim()
    if ($r -match 'OPEN')    { return $true }
    if ($r -match 'BLOCKED') { return $false }
  } catch { }
  return $null
}

function Ensure-UsbipFirewall {
  # IP хоста, как его видит WSL: в NAT-режиме usbipd цепляется именно к шлюзу по умолчанию.
  $hostIp = $null
  try {
    $route = (Wsl "ip route show default 2>/dev/null" | Out-String)
    if ($route -match 'via\s+(\d+\.\d+\.\d+\.\d+)') { $hostIp = $matches[1] }
  } catch { }
  # нет шлюза (mirrored-режим Win11 использует 127.0.0.1 и другой путь) — не лезем
  if (-not $hostIp) { return }

  if ((Test-UsbipPort $hostIp) -ne $false) { return }  # OPEN или "не знаю" -> не мешаем

  Write-Host ""
  Warn "Порт 3240 (usbipd) закрыт из WSL для хоста $hostIp — attach так не пройдёт."
  Write-Host "    Причина: правило фаервола usbipd (LocalSubnet) не покрывает NAT-подсеть WSL." -ForegroundColor Cyan

  # своё правило уже есть, а порт всё равно закрыт -> дело не в области адреса
  if (Get-NetFirewallRule -DisplayName $script:UsbipFwRuleName -ErrorAction SilentlyContinue) {
    Warn "Правило '$($script:UsbipFwRuleName)' уже добавлено, но порт закрыт — похоже, режет сторонний антивирус/фаервол."
    Write-Host "    Разреши в нём входящий TCP 3240 и запусти prepare.ps1 снова." -ForegroundColor Cyan
    return
  }

  $ans = Read-Host "Добавить правило фаервола (входящий TCP 3240 для приватной сети WSL)? [Y/n]"
  if ($ans -match '^[nN]') {
    Warn "Ок, фаервол не трогаю. attach, скорее всего, не пройдёт — открой порт 3240 вручную."
    return
  }

  # Область: приватный диапазон WSL. NAT-подсеть WSL плавает при пересоздании сети,
  # поэтому берём весь 172.16.0.0/12 (наружу не маршрутизируется) — переживает смену
  # подсети. Если хост почему-то вне 172.16/12 — точечно /24 вокруг него.
  $remote = "172.16.0.0/12"
  if ($hostIp -notmatch '^172\.(1[6-9]|2[0-9]|3[01])\.') { $remote = ($hostIp -replace '\.\d+$', '.0/24') }

  try {
    New-NetFirewallRule -DisplayName $script:UsbipFwRuleName -Direction Inbound `
      -Action Allow -Protocol TCP -LocalPort 3240 -RemoteAddress $remote -Profile Any | Out-Null
    Ok "Правило фаервола добавлено (входящий TCP 3240, $remote)."
  } catch {
    Warn "Не смог добавить правило фаервола: $_"
    Write-Host "    Добавь вручную из админского PowerShell и повтори:" -ForegroundColor Cyan
    Write-Host "    New-NetFirewallRule -DisplayName '$($script:UsbipFwRuleName)' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 3240 -RemoteAddress $remote -Profile Any" -ForegroundColor Cyan
    return
  }

  # судим по факту, а не по факту создания правила
  Start-Sleep -Milliseconds 500
  if ((Test-UsbipPort $hostIp) -eq $true) {
    Ok "Порт 3240 открылся — attach должен пройти."
  } else {
    Warn "Правило добавил, но порт всё ещё закрыт — вероятно, режет сторонний антивирус/фаервол."
    Write-Host "    Разреши входящий TCP 3240 в нём и запусти prepare.ps1 снова." -ForegroundColor Cyan
    # намеренно НЕ Die: даём циклу attach попробовать (вдруг зонд ошибся); если нет —
    # штатный отказ 'Флешка не появилась в WSL' ниже отработает как обычно.
  }
}

$script:UsbipBusid = $null
$script:UsbipProc  = $null

# VID:PID выбранной флешки через PnP-дерево (DiskDrive -> родитель USB\VID_..&PID_..)
function Get-DiskUsbId($disk) {
  try {
    $dd = Get-CimInstance Win32_DiskDrive -ErrorAction Stop | Where-Object { $_.Index -eq $disk.Number }
    if (-not $dd) { return $null }
    $pnp = $dd.PNPDeviceID
    # поднимаемся к родителю (обычно USB\VID_xxxx&PID_xxxx\...)
    $parent = (Get-PnpDeviceProperty -InstanceId $pnp -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop).Data
    if ($parent -match 'VID_([0-9A-Fa-f]{4})&PID_([0-9A-Fa-f]{4})') {
      return ("{0}:{1}" -f $matches[1],$matches[2]).ToLower()
    }
  } catch { }
  return $null
}

# строки 'usbipd list' без падения на stderr-инфо
function Get-UsbipdListLines {
  $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
  try { return (& usbipd.exe list 2>&1 | ForEach-Object { "$_" }) }
  finally { $ErrorActionPreference = $old }
}
# Attach СБИВАЕТ устройство с шины. Замер 17.07.2026, Win10, живой WSL:
#   до attach          -> busid есть в 'usbipd list'
#   сразу после отказа -> строки busid НЕТ вообще (уходит в Persisted)
#   через ~5 c         -> вернулось
# Bind этого НЕ делает (проверено: 15 c подряд устройство на месте).
# Поэтому перед КАЖДОЙ попыткой ждём физического возврата устройства на шину,
# иначе следующая попытка бьёт в пустоту и сбивает его снова — так скрипт
# дрался сам с собой, а это выглядело «флаком железа».
# Слепой Start-Sleep между попытками НЕ помогает (замер: пауза 3 c после
# возврата дала 5,5,9 и 2 отказа из 5 — не лучше нуля). Не возвращать.
function Wait-UsbDevicePresent($busid, [int]$timeoutSec = 20) {
  $pat = "^" + [regex]::Escape($busid) + "\s"
  $t = 0.0
  while ($t -lt $timeoutSec) {
    if (Get-UsbipdListLines | Where-Object { $_ -match $pat }) { return $true }
    Start-Sleep -Milliseconds 500
    $t += 0.5
  }
  return $false
}
function Attach-Usbipd($disk) {
  Ensure-Usbipd
  Ensure-UsbipFirewall   # порт 3240 из WSL: проверить и, если закрыт, предложить открыть — ДО цикла attach
  # 1) пробуем определить BUSID автоматически по VID:PID выбранной флешки
  $busid = $null
  $want = Get-DiskUsbId $disk
  $lines = Get-UsbipdListLines
  if ($want) {
    $hits = @()
    foreach ($ln in $lines) {
      if ($ln -match '^\s*(\d+-\d+)\s+([0-9A-Fa-f]{4}:[0-9A-Fa-f]{4})') {
        if ($matches[2].ToLower() -eq $want) { $hits += $matches[1] }
      }
    }
    if ($hits.Count -eq 1) { $busid = $hits[0]; Ok "Флешка определена автоматически: BUSID $busid (USB $want)" }
    elseif ($hits.Count -gt 1) { Warn "Несколько USB-устройств с ID $want — выбери BUSID вручную." }
  }

  # 2) fallback — показать список и спросить
  if (-not $busid) {
    Info "Не удалось определить BUSID автоматически. Найди свою флешку в списке (столбец BUSID):"
    $lines | ForEach-Object { Write-Host $_ }
    $busid = Read-Host "Введи BUSID флешки (напр. 11-4)"
    if ($busid -notmatch '^\d+-\d+$') { Die "BUSID '$busid' не похож на правильный (формат N-N)." }
  }
  $script:UsbipBusid = $busid

  # modprobe — разовая команда. WSL живым держит НЕ она, а $script:WslKeepAlive.
  Info "modprobe usb-storage/uas..."
  Wsl "modprobe usb-storage; modprobe uas; echo ok" | Out-Null

  Invoke-Usbipd bind --busid $busid

  # Однократный attach с повторами (без вечного --auto-attach: тот на некоторых
  # контроллерах зацикливается, дёргает флешку и плодит окна автозапуска).
  # Успех определяем ТОЛЬКО по коду возврата (проверено вживую: RC=0 успех,
  # RC=1 отказ) — как в блоке 'wsl --mount' выше. Поиск слов в тексте
  # ('error|failed|state') не годится: 'state' встречается в безобидном выводе,
  # а настоящая причина отказа при этом выбрасывалась и диагностика шла вслепую.
  Info "Прицепляю флешку к WSL (attach с повторами)..."
  # Лимит 40. Обоснование — замер, а не теория. Win10, живой WSL, ожидание
  # возврата устройства перед каждой попыткой; 40 циклов, 0 отказов:
  #   SanDisk 0781:5595, порт 11-3: 4,2,2,1,1,1,8,7,4,1   -> макс 8
  #   SanDisk 0781:5595, порт 11-4: 1,9,2,4,4,3,6,10,4,3  -> макс 10
  #   флешка 1f75:0918,  порт 11-4: 4,4,2,9,5,8,5,6,7,15  -> макс 15
  # Ни флешка, ни порт роли не играют — распределение одно и то же.
  # ХВОСТ ТЯЖЁЛЫЙ: каждая новая выборка сдвигала максимум (8 -> 10 -> 15),
  # настоящий край НЕ ИЗВЕСТЕН. Поэтому запас щедрый, а не "в два раза от
  # наблюдённого". Цена лимита ~0: слепых пауз нет, попытка ~1-2 c, лимит
  # тратится только в плохом случае. При лимите 5 падала треть прогонов.
  # НЕ ЗАНИЖАТЬ, даже если "всегда проходит с первой".
  $maxAttempts = 40
  $attached = $false
  for ($a = 1; $a -le $maxAttempts; $a++) {
    Assert-WslKeepAlive     # без запущенного дистрибутива attach бессмыслен
    if (-not (Wait-UsbDevicePresent $busid)) {
      Warn "Устройство $busid не вернулось на шину за 20 c - пробую attach вслепую."
    }
    $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    $out = (& usbipd.exe attach --wsl --busid $busid 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $rc  = $LASTEXITCODE
    $ErrorActionPreference = $old

    if ($out) { Write-Host $out }   # usbipd называет причину внятно — не выбрасывать
    if ($rc -eq 0) { $attached = $true; Ok "attach прошёл с попытки $a (RC=0)."; break }

    Warn "Попытка $a из $maxAttempts не удалась (RC=$rc)."
    # 'already attached' — НЕ успех: привязка может висеть от умершего экземпляра
    # WSL, а устройства в живом при этом нет. Отцепляем и пробуем заново.
    if ($out -match 'already attached') {
      Info "usbipd считает устройство уже прицепленным - отцепляю и повторяю."
      $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
      & usbipd.exe detach --busid $busid 2>&1 | ForEach-Object { Write-Host $_ }
      $ErrorActionPreference = $old
      Start-Sleep -Seconds 2
      continue
    }
    # Слепой паузы здесь нет намеренно: ждём возврата устройства (в начале цикла).
  }
  if (-not $attached) {
    Warn "usbipd об успехе не отчитался - проверяю, появилось ли устройство фактически."
    Start-Sleep -Seconds 2
  }

  # ждём появления блочного устройства в WSL (до ~40 c)
  Info "Жду, пока ядро создаст блочное устройство..."
  $found = $false
  for ($t=0; $t -lt 20; $t++) {
    Start-Sleep -Seconds 2
    $has = (Wsl "lsblk -dpno NAME,SIZE,TYPE,MODEL | grep -i disk | grep -iv 'Virtual Disk'") 2>$null
    if ($has -match "sd") { $found = $true; break }
  }
  if (-not $found) { Die "Флешка не появилась в WSL за ~40 c. Причину смотри в тексте usbipd выше. Если ошибок там нет - передёрни флешку/USB-порт и повтори." }
  Ok "Флешка в WSL."
  return $true
}

function Detach-Usbipd {
  if ($script:UsbipProc -and -not $script:UsbipProc.HasExited) {
    Stop-Process -Id $script:UsbipProc.Id -Force -ErrorAction SilentlyContinue
  }
  # ВНИМАНИЕ. Здесь стояло веерное убийство всех процессов с именем 'usbipd':
  #   Get-Process usbipd | Where-Object { $_.Id -ne $PID } | Stop-Process -Force
  # Писалось оно под эпоху '--auto-attach', который оставлял висеть долгоживущий
  # usbipd.exe. Auto-attach больше не используется (см. комментарий у attach выше),
  # и единственный процесс с именем 'usbipd' в системе — САМА СЛУЖБА usbipd.
  # Проверено 17.07.2026 на Win10: PID службы (Win32_Service.ProcessId) совпадает
  # с Id из Get-Process usbipd. То есть обёртка на выходе расстреливала службу,
  # после каждого прогона она оставалась Stopped при StartType=Automatic.
  # Прицельного Stop-Process по $script:UsbipProc выше достаточно. Не возвращать.
  if ($script:UsbipBusid) {
    $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    try {
      & usbipd.exe detach --busid $script:UsbipBusid 2>&1 | Write-Host
      # После detach устройство физически уходит с шины и отсутствует в 'usbipd list'
      # ~6,0 c (замер 17.07.2026 днём, ASMedia). unbind в этом окне честно печатает
      # 'no device' и НЕ отвязывает — устройство остаётся Shared до следующего прогона.
      # Слепой Start-Sleep 3 провалился 10/10: лечит не пауза, а ожидание ФАКТА.
      # Симметрично ожиданию перед attach выше. Таймаут 20 c при измеренных 6 — тройной запас.
      if (-not (Wait-UsbDevicePresent $script:UsbipBusid)) {
        Warn "Устройство $($script:UsbipBusid) не вернулось на шину за 20 c - unbind, скорее всего, не сработает."
      }
      & usbipd.exe unbind --busid $script:UsbipBusid 2>&1 | Write-Host
    } finally { $ErrorActionPreference = $old }
  }
}

# ---------------------------------------------------------------- 7. disk name in WSL
function Find-WslDisk([double]$sizeBytes) {
  # Диски самой виртуалки WSL подписаны MODEL='Virtual Disk'. Настоящая флешка
  # (проброшенная через usbipd/mount) имеет реальную модель и совпадающий размер.
  # usbipd/auto-attach иногда создаёт устройство с задержкой — поэтому ждём с ретраями.
  $targetGB = [math]::Round($sizeBytes/1GB,1)
  $cand = @()

  for ($try = 0; $try -lt 15; $try++) {
    $raw = (Wsl "lsblk -dbpno NAME,SIZE,TYPE,MODEL") 2>$null
    $cand = @()
    foreach ($ln in ($raw -split "`n")) {
      $t = $ln.Trim()
      if (-not $t) { continue }
      if ($t -match '^(\S+)\s+(\d+)\s+(\S+)\s*(.*)$') {
        $name=$matches[1]; $bytes=[double]$matches[2]; $type=$matches[3]; $model=$matches[4].Trim()
        if ($type -ne "disk") { continue }
        if ($model -match 'Virtual Disk') { continue }   # диск самой WSL — пропускаем
        $cand += [pscustomobject]@{ Name=$name; GB=[math]::Round($bytes/1GB,1); Model=$model; Bytes=$bytes }
      }
    }
    if ($cand.Count -ge 1) { break }
    Start-Sleep -Seconds 2   # ещё не видно — ждём (устройство/auto-attach «устаканивается»)
  }

  if ($cand.Count -eq 0) {
    Die "Не нашёл флешку в WSL за ~30 c (все диски — Virtual Disk). Возможно, auto-attach колотит устройство: передёрни флешку и повтори."
  }

  if ($cand.Count -eq 1) {
    $pick = $cand[0]
  } else {
    $pick = $cand | Sort-Object { [math]::Abs($_.Bytes - $sizeBytes) } | Select-Object -First 1
    Warn "Кандидатов несколько, выбрал ближайший по размеру: $($pick.Name) ($($pick.GB)GB, $($pick.Model))"
  }

  $diff = [math]::Abs($pick.Bytes - $sizeBytes) / $sizeBytes
  if ($diff -gt 0.15) {
    Warn "Размер найденного диска $($pick.Name) ($($pick.GB)GB) заметно отличается от выбранного (~${targetGB}GB)."
    $ok = Read-Host "Это точно твоя флешка $($pick.Name)? (y/n)"
    if ($ok -notmatch '^[yY]') { Die "Отмена — устройство не подтверждено." }
  }
  return $pick.Name
}

# ---------------------------------------------------------------- MAIN
try {
  Ensure-Wsl
  Start-WslKeepAlive
  Ensure-WslNet "github.com"
  Deliver-Script
  $arch = Choose-Arch
  $disk = Choose-UsbDisk

  $useMount = $false
  if ($IsWin11) { $useMount = Attach-Win11 $disk.Number }
  if (-not $useMount) { Attach-Usbipd $disk | Out-Null }

  $dev = Find-WslDisk $disk.Size
  Ok "Целевое устройство в WSL: $dev"

  # env-строка для DRY_RUN (подставляется в bash-команду ниже)
  $DR = if ($DryRun) { "1" } else { "0" }
  if ($DryRun) { Warn "DRY-RUN: на диск не будет записано ничего." }

  Info "Запускаю разметку (prepare-linux.sh)..."
  Write-Host ("-"*70)
  wsl.exe -d $Distro -u root -- bash -c "cd /root && DRY_RUN=$DR ARCH=$arch ASSUME_YES=1 bash prepare-linux.sh $dev"
  $rc = $LASTEXITCODE
  Write-Host ("-"*70)
  if ($rc -ne 0) { Die "prepare-linux.sh завершился с ошибкой (код $rc). Флешку не извлекаю." }

  # При dry-run итог печатает сам prepare-linux.sh (диск не тронут) - не дублируем
  # и НЕ зовём нести флешку в роутер: она не подготовлена.
  if (-not $DryRun) {
    Ok "Готово! Флешка подготовлена."
    Write-Host ""
    Write-Host "Дальше - на роутере:" -ForegroundColor Cyan
    Write-Host "  1. Вставь флешку в Keenetic."
    Write-Host "  2. Веб-интерфейс -> Общие настройки -> включи OPKG и Ext-файловую систему."
    Write-Host "  3. Страница OPKG -> выбери накопитель 'OPKG' -> Сохранить."
  }
}
finally {
  # return the flash drive to the system correctly
  if ($useMount) {
    try { wsl.exe --unmount "\\.\PHYSICALDRIVE$($disk.Number)" 2>$null } catch {}
  } else {
    Detach-Usbipd
  }
  try { Restore-WslDns } finally { Stop-WslKeepAlive }
}

Write-Host ""
Read-Host "Готово. Нажми Enter для выхода"
