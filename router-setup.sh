#!/bin/sh
#
# router-setup.sh — настройка Keenetic/Netcraze после установки Entware
# Запуск НА РОУТЕРЕ (после установки Entware), по SSH (порт 222).
#
# Установка на чистом Entware: команда с повторами opkg описана в README.
#
# МЕНЮ при запуске:
#   1) Полная настройка (swap, пакеты и установка программы)
#   2) Только установка программы
#   3) Обслуживание (swap и SSH-222)
#   0) Назад в консоль
#   q) Выход
#
# Окружение: BusyBox ash (не bash!). Только POSIX sh + возможности busybox.
# --- цвета (busybox поддерживает printf с escape) ---
C_G="$(printf '\033[32m')"; C_Y="$(printf '\033[33m')"; C_R="$(printf '\033[31m')"
C_C="$(printf '\033[36m')"; C_0="$(printf '\033[0m')"
info() { printf '%s[i]%s %s\n' "$C_C" "$C_0" "$*"; }
ok()   { printf '%s[v]%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_Y" "$C_0" "$*"; }
err()  { printf '%s[x]%s %s\n' "$C_R" "$C_0" "$*" 1>&2; }
die()  { err "$*"; exit 1; }
# Интерактивный ввод под `wget | sh`: читаем с терминала
TTY=/dev/tty
ask() { # ask "вопрос" -> ответ в stdout; ошибка при EOF или без tty
  _q="$1"
  [ -e "$TTY" ] || return 1
  printf '%s' "$_q" > "$TTY" || return 1
  read -r _a < "$TTY" || return 1
  printf '%s' "$_a"
}
# Установщик XKeen с fallback: сначала GitHub, при недоступности — jsDelivr.
# Запуск через /dev/tty, т.к. установщик интерактивный, а наш stdin занят трубой.
XKEEN_GH="https://raw.githubusercontent.com/jameszeroX/XKeen/main/install.sh"
XKEEN_CDN="https://cdn.jsdelivr.net/gh/jameszeroX/XKeen@main/install.sh"
# Скачивание с таймаутами. Без --connect-timeout мёртвый IP вешает скрипт НАВСЕГДА:
# у raw.githubusercontent.com несколько A-записей, и часть из них может не отвечать
# (проверено 16.07.2026: 185.199.110.133 висел, 185.199.111.133 отдавал за 5 мс).
# --retry сам переберёт адреса; -f не даст HTML-странице ошибки уехать в sh.
_fetch() { curl -fsSL --connect-timeout 10 --max-time 120 --retry 2 "$1"; }
run_xkeen_installer() {
  info "--- Установка XKeen ---"
  command -v curl >/dev/null 2>&1 || { info "Ставлю curl (нужен установщику XKeen)..."; opkg install curl >/dev/null 2>&1; }
  command -v curl >/dev/null 2>&1 || { err "curl не установился — установщик XKeen не скачать."; return 1; }
  if [ ! -e "$TTY" ]; then
    warn "Нет терминала (/dev/tty) — не могу запустить интерактивный установщик."
    warn "Запусти вручную:"
    printf '  cd /tmp && sh -c "$(curl -sSL %s)"\n' "$XKEEN_GH"
    return 1
  fi

  # Качаем СРАЗУ, без предварительной проверки --spider: проверка отдельным
  # запросом ничего не гарантирует (следующий запрос уйдёт на другой IP), а её
  # зависание не даёт сработать фолбэку на зеркало. Фолбэк — по ОТКАЗУ скачивания.
  _installer=/tmp/xkeen-install.sh
  _src="$XKEEN_GH"
  info "Качаю установщик XKeen с GitHub..."
  if _fetch "$XKEEN_GH" > "$_installer" 2>/dev/null && [ -s "$_installer" ]; then
    ok "Установщик получен с GitHub."
  else
    warn "GitHub недоступен — переключаюсь на зеркало jsDelivr."
    _src="$XKEEN_CDN"
    if _fetch "$XKEEN_CDN" > "$_installer" 2>/dev/null && [ -s "$_installer" ]; then
      ok "Установщик получен с jsDelivr."
    else
      rm -f "$_installer"
      err "Не удалось скачать установщик XKeen ни с GitHub, ни с jsDelivr."
      warn "Проверь интернет на роутере и попробуй вручную:"
      printf '  cd /tmp && sh -c "$(curl -sSL %s)"\n' "$XKEEN_GH"
      return 1
    fi
  fi

  info "Запускаю установщик XKeen (интерактивный — ответь на его вопросы)..."
  echo
  # ввод/вывод установщика привязываем к терминалу
  ( cd /tmp && sh "$_installer" ) < "$TTY" > "$TTY" 2>&1
  _rc=$?
  rm -f "$_installer"
  echo
  if [ "$_rc" -eq 0 ]; then
    ok "Установщик XKeen завершился."
  else
    warn "Установщик XKeen вернул код $_rc. Если что-то пошло не так — запусти вручную:"
    printf '  cd /tmp && sh -c "$(curl -sSL %s)"\n' "$_src"
  fi
  return "$_rc"
}
# ----------------------------------------------------------------------------
# DROPBEAR — фикс протухшего pid-файла (SSH на 222 не поднимается после ребута)
#
# Штатный S51dropbear из Entware считает демон живым по формуле
#   [ -f $PIDFILE ] && [ -d /proc/`cat $PIDFILE` ]
# то есть проверяет только СУЩЕСТВОВАНИЕ каталога /proc/<PID>, не сверяя, ЧЕЙ
# это процесс. Сам pid-файл лежит на ext4 флешки и переживает перезагрузку.
# После ребута его номер занимает другой процесс (на этом железе — tsmb-server,
# встроенный SMB Keenetic), скрипт решает «уже запущен», молча выходит — и на
# порту 222 никто не слушает. Ребут не лечит: pid-файл каждый раз тот же.
# Лечение: сверять /proc/<PID>/comm и удалять протухший pid-файл перед стартом.
# ----------------------------------------------------------------------------
fix_dropbear() {
  echo
  info "--- Фикс SSH-222: протухший pid-файл dropbear ---"
  DB_INIT="/opt/etc/init.d/S51dropbear"
  if ! opkg list-installed 2>/dev/null | grep -q '^dropbear '; then
    warn "Пакет dropbear не установлен — фикс не нужен."
    return 1
  fi
  if [ ! -f "$DB_INIT" ]; then
    warn "Не найден $DB_INIT — пропускаю."
    return 1
  fi
  if grep -q '/proc/\$pid/comm' "$DB_INIT" 2>/dev/null; then
    ok "Фикс уже накатан ранее."
    return 0
  fi
  if [ ! -f "${DB_INIT}.bak" ]; then
    cp "$DB_INIT" "${DB_INIT}.bak" && info "Оригинал сохранён: ${DB_INIT}.bak"
  fi
  cat > "$DB_INIT" << 'DBEOF'
#!/bin/sh
# СИНХРОН: этот init-скрипт существует в ДВУХ копиях: standalone S51dropbear
# и heredoc DBEOF внутри router-setup.sh. Правишь одну - правь обе.
# Место сверки: kill в stop() под охраной dropbear_status.

PATH=/opt/bin:/opt/sbin:/sbin:/bin:/usr/sbin:/usr/bin

DROPBEAR="/opt/sbin/dropbear"

. /opt/etc/config/dropbear.conf

PIDFILE="${PIDFILE:-/opt/var/run/dropbear.pid}"

# Демон считается живым, только если PID из pid-файла реально принадлежит
# процессу dropbear. Раньше проверялось лишь наличие /proc/<PID>, из-за чего
# после ребута чужой процесс (например tsmb-server), занявший тот же PID,
# выдавался за живой dropbear -> start молча ничего не делал.
dropbear_status ()
{
        pid=$(cat "$PIDFILE" 2>/dev/null) || return 1
        [ -n "$pid" ] || return 1
        [ -d "/proc/$pid" ] || return 1
        case "$(cat "/proc/$pid/comm" 2>/dev/null)" in
                dropbear) return 0 ;;
                *)        return 1 ;;
        esac
}

start()
{
        # подчищаем протухший pid-файл, оставшийся от прошлой загрузки
        if [ -f "$PIDFILE" ] && ! dropbear_status
        then
                rm -f "$PIDFILE"
        fi
        $DROPBEAR -p $PORT -P $PIDFILE
}

stop()
{
        # kill только если pid реально принадлежит dropbear: иначе restart на
        # протухшем pid-файле убил бы чужой процесс (tsmb-server), занявший PID.
        if dropbear_status
        then
                kill `cat $PIDFILE`
        fi
        rm -f "$PIDFILE"
}
case "$1" in
        start)
                if dropbear_status
                then
                        echo dropbear already running
                else
                        start
                fi
                ;;
        stop)
                if dropbear_status
                then
                        stop
                else
                        echo dropbear is not running
                        rm -f "$PIDFILE"
                fi
                ;;
        status)
                if dropbear_status
                then
                        echo dropbear already running
                else
                        echo dropbear is not running
                fi
                ;;

        restart)
                stop
                sleep 3
                start
                ;;
        *)
                echo "Usage: $0 {start|stop|restart|status}"
                ;;
esac
DBEOF
  chmod +x "$DB_INIT"
  if sh -n "$DB_INIT" 2>/dev/null; then
    ok "S51dropbear пропатчен (проверка /proc/PID/comm + очистка протухшего pid)."
  else
    warn "Синтаксическая ошибка в новом $DB_INIT — откатываю."
    [ -f "${DB_INIT}.bak" ] && cp "${DB_INIT}.bak" "$DB_INIT"
    return 1
  fi
  # если демон сейчас не слушает 222 — поднимаем
  if "$DB_INIT" status 2>/dev/null | grep -q 'not running'; then
    info "Запускаю dropbear..."
    "$DB_INIT" start >/dev/null 2>&1
  fi
  if netstat -tln 2>/dev/null | grep -q ':222 '; then
    ok "SSH слушает порт 222."
  else
    warn "Порт 222 не слушается. Проверь: $DB_INIT start"
  fi
  warn "Учти: opkg upgrade dropbear затирает патч — прогони этот пункт заново."
  return 0
}
# ----------------------------------------------------------------------------
# SWAP — диагностика + включение (человекочитаемо)
# ----------------------------------------------------------------------------
find_swap() { blkid 2>/dev/null | grep 'LABEL="SWAP"' | cut -d: -f1 | head -n1; }
swap_size_mb() { # размер включённого swap в МБ по /proc/swaps (аргумент — устройство)
  _dev="$1"
  awk -v d="$_dev" '$1==d { printf "%d", $3/1024 }' /proc/swaps 2>/dev/null
}
setup_swap() {
  echo
  info "--- Swap: проверка и включение ---"
  # /opt — чтобы при необходимости угадать swap-раздел на том же диске
  OPT_DEV="$(grep ' /opt ' /proc/mounts 2>/dev/null | awk '{print $1}' | head -n1)"
  SWAP_DEV="$(find_swap)"
  if [ -n "$SWAP_DEV" ]; then
    ok "Раздел найден по метке SWAP: $SWAP_DEV"
    # Уже активен? Тогда сигнатура заведомо на месте — mkswap не трогаем.
    if grep -q "^$SWAP_DEV " /proc/swaps 2>/dev/null; then
      ok "Swap-сигнатура на месте (раздел уже активен)."
    else
      # Не активен — пробуем включить как есть; если не вышло, создаём сигнатуру.
      swapon "$SWAP_DEV" 2>/dev/null
      if grep -q "^$SWAP_DEV " /proc/swaps 2>/dev/null; then
        ok "Swap-сигнатура на месте."
      else
        info "Swap не включается — создаю сигнатуру (mkswap)..."
        if mkswap -L SWAP "$SWAP_DEV" >/dev/null 2>&1; then
          ok "Сигнатура создана."
        else
          warn "Не удалось создать swap-сигнатуру на $SWAP_DEV."
        fi
      fi
    fi
  else
    warn "Раздел с меткой SWAP не найден — ищу по разметке..."
    if [ -n "$OPT_DEV" ] && [ "${OPT_DEV%2}" != "$OPT_DEV" ]; then
      GUESS="${OPT_DEV%2}1"   # sdX2 -> sdX1
      if [ -b "$GUESS" ]; then
        info "Похоже на swap-раздел: $GUESS — ставлю метку SWAP и сигнатуру..."
        if mkswap -L SWAP "$GUESS" >/dev/null 2>&1; then
          SWAP_DEV="$GUESS"
          ok "Метка и сигнатура поставлены: $SWAP_DEV"
        else
          warn "Не удалось разметить $GUESS как swap."
        fi
      else
        warn "Подходящий раздел ($GUESS) не найден."
      fi
    else
      warn "Не удалось определить первый раздел диска /opt — swap не настроить автоматически."
    fi
  fi
  if [ -z "$SWAP_DEV" ]; then
    warn "SWAP выключен: раздел не найден. (Флешка сделана без swap-раздела?)"
    return 1
  fi
  # включаем (если ещё не включён)
  if grep -q "^$SWAP_DEV " /proc/swaps 2>/dev/null; then
    ok "SWAP включён ($(swap_size_mb "$SWAP_DEV") МБ): $SWAP_DEV"
  else
    swapon "$SWAP_DEV" 2>/dev/null
    if grep -q "^$SWAP_DEV " /proc/swaps 2>/dev/null; then
      ok "SWAP включён ($(swap_size_mb "$SWAP_DEV") МБ): $SWAP_DEV"
    else
      warn "SWAP не включился ($SWAP_DEV). Проверь вручную: swapon $SWAP_DEV"
      return 1
    fi
  fi
  # автозапуск при загрузке (поиск по метке — устойчиво к смене буквы диска)
  cat > /opt/etc/init.d/S02swap << 'SWAPEOF' || return 1
#!/bin/sh
# Активация swap по метке SWAP (без findfs/fstab, устойчиво к смене буквы диска)
find_swap() { blkid | grep 'LABEL="SWAP"' | cut -d: -f1 | head -n1; }
case "$1" in
  start)
    DEV="$(find_swap)"
    [ -z "$DEV" ] && { echo "swap: раздел с меткой SWAP не найден"; exit 1; }
    swapon "$DEV" 2>/dev/null && echo "swap on: $DEV" || echo "swap уже включён: $DEV"
    ;;
  stop)
    DEV="$(find_swap)"
    [ -n "$DEV" ] && swapoff "$DEV" 2>/dev/null && echo "swap off: $DEV"
    ;;
  *) echo "usage: $0 {start|stop}" ;;
esac
SWAPEOF
  chmod +x /opt/etc/init.d/S02swap || return 1
  ok "Автозапуск swap настроен: /opt/etc/init.d/S02swap"
  return 0
}
# ----------------------------------------------------------------------------
# Пакеты + компоненты + пароль (полная настройка)
# ----------------------------------------------------------------------------
setup_packages() {
  echo
  info "--- Обновление opkg и базовые пакеты ---"
  opkg update || warn "opkg update завершился с ошибкой (проверь интернет на роутере)."
  info "opkg upgrade (может занять время)..."
  opkg upgrade 2>/dev/null || warn "opkg upgrade завершился с предупреждениями."
  # ca-bundle/ca-certificates — для HTTPS; curl и tar — требования установщика XKeen;
  # nano/vim — редакторы конфигов.
  for pkg in ca-bundle ca-certificates curl tar nano vim; do
    if opkg list-installed 2>/dev/null | grep -q "^$pkg "; then
      ok "$pkg уже установлен."
    else
      info "Устанавливаю $pkg..."
      opkg install "$pkg" >/dev/null 2>&1 && ok "$pkg установлен." || warn "Не удалось установить $pkg."
    fi
  done
}
check_components() {
  echo
  info "--- Компоненты Keenetic (для XKeen) ---"
  # Эти компоненты ставятся в ВЕБ-интерфейсе роутера, из shell не поставить — только проверяем.
  NF_OK=0
  if [ -d /proc/sys/net/netfilter ] || lsmod 2>/dev/null | grep -q nf_; then
    NF_OK=1
  fi
  if [ "$NF_OK" = 1 ]; then
    ok "Netfilter-модули присутствуют."
  else
    warn "Netfilter не обнаружен. Включи в вебе: Общие настройки -> компонент «Модули ядра подсистемы Netfilter»."
  fi
  if [ -d /proc/sys/net/ipv6 ]; then
    ok "IPv6 включён в ядре."
  else
    warn "IPv6 не обнаружен. Для XKeen включи IPv6 в вебе (если требуется твоей конфигурацией)."
  fi
  # ВАЖНО: встроенный SSH Keenetic (порт 22) НЕ отключать — это единственный
  # путь на роутер, если Entware-овый dropbear на 222 не поднялся. Логин —
  # пользователь из веб-панели (обычно admin), затем в CLI: exec sh
  info "Встроенный SSH Keenetic (порт 22) оставь включённым — это аварийный доступ."
  info "Вход: ssh -p 22 <юзер_из_вебки>@<ip_роутера>, далее в CLI команда: exec sh"
}
offer_password_change() {
  echo
  info "--- Безопасность: пароль SSH (dropbear) ---"
  warn "Пароль по умолчанию 'keenetic' небезопасен. Рекомендуется сменить."
  ANS="$(ask "Сменить пароль root сейчас? [y/N]: ")"
  case "$ANS" in
    y|Y|yes|Yes)
      if [ -e "$TTY" ]; then
        passwd root < "$TTY" > "$TTY" 2>&1 && ok "Пароль изменён." || warn "Смена пароля не удалась."
      else
        warn "Нет терминала — смени вручную командой: passwd root"
      fi
      ;;
    *)
      info "Пропущено. Сменить позже: passwd root"
      ;;
  esac
}
# ----------------------------------------------------------------------------
# Сценарии меню
# ----------------------------------------------------------------------------
mode_xkeen_full() {
  setup_swap
  setup_packages
  check_components
  fix_dropbear
  offer_password_change
  run_xkeen_installer || return $?
  echo
  ok "Полная настройка завершена. Рекомендуется перезагрузить роутер: reboot"
}
mode_xkeen_only() {
  run_xkeen_installer || return $?
  echo
  ok "Готово. Если XKeen установлен впервые — рекомендуется reboot."
}
mode_swap_only() {
  setup_swap || return $?
  echo
  ok "Swap готов. Текущее состояние (/proc/swaps):"
  head -n1 /proc/swaps 2>/dev/null
  grep -v '^Filename' /proc/swaps 2>/dev/null || warn "swap не активен."
}
mode_dropbear_only() {
  fix_dropbear
}
install_with_swap() {
  if ! setup_swap; then
    err "Не удалось настроить swap. Запусти хелпер снова и выбери «Только установка программы»."
    return 1
  fi
  "$@"
}
download_file() {
  case "${3:-wget}" in
    wget) wget -T 10 -t 2 -O "$2" "$1" ;;
    curl) _fetch "$1" > "$2" ;;
    *) return 1 ;;
  esac && [ -s "$2" ]
}
download_script() {
  download_file "$1" "$2" "${3:-wget}" && grep -q '^#!' "$2" && sh -n "$2"
}
feed_has_package() {
  wget -qO- -T 8 -t 1 "$1/Packages.gz" | gzip -dc 2>/dev/null | grep -Fxq "Package: $2"
}
package_installed() {
  opkg status "$1" 2>/dev/null | grep -Eq '^Status: .* installed$'
}

download_tachyon_script() {
  info "Скачиваю установщик Tachyon с GitHub через $1..."
  if download_script "$2" "$4" "$1"; then
    return 0
  fi
  warn "$1 не получил установщик с GitHub. Пробую jsDelivr."
  download_script "$3" "$4" "$1"
}

ensure_tachyon_dependency() {
  local dependency="$1" attempt
  command -v "$dependency" >/dev/null 2>&1 && return 0

  info "Обновляю списки пакетов Entware..."
  opkg update || warn "Не все списки пакетов обновились. Пробую установить $dependency."
  info "Устанавливаю $dependency для Tachyon..."
  for attempt in 1 2 3; do
    if opkg install "$dependency" && command -v "$dependency" >/dev/null 2>&1; then
      return 0
    fi
    if [ "$attempt" -lt 3 ]; then
      warn "Не удалось установить $dependency. Повторяю через 2 секунды."
      sleep 2
    fi
  done
  err "Не удалось установить $dependency после трёх попыток. Проверь доступ к репозиторию Entware и повтори запуск."
  return 1
}

run_tachyon_installer() (
  _edition="$1"
  _channel="$2"
  shift 2
  _url="https://raw.githubusercontent.com/Dushnilin/tachyon/main/install.sh"
  _mirror="https://cdn.jsdelivr.net/gh/Dushnilin/tachyon@main/install.sh"
  info "--- Установка Tachyon 2.x (редакция: $_edition) ---"
  command -v tar >/dev/null 2>&1 || die "Для распаковки нужен tar: opkg install tar"
  ensure_tachyon_dependency ipset || exit 1
  mkdir -p /opt/tmp || die "Не удалось создать /opt/tmp."
  _installer="$(mktemp /opt/tmp/tachyon-install.XXXXXX)" || die "Не удалось создать временный файл."
  trap 'rm -f "$_installer"' 0
  trap 'exit 1' HUP INT TERM

  _fetcher=wget
  command -v curl >/dev/null 2>&1 && _fetcher=curl
  if ! download_tachyon_script "$_fetcher" "$_url" "$_mirror" "$_installer"; then
    if [ "$_fetcher" = wget ]; then
      warn "wget не получил установщик и с jsDelivr. Переключаюсь на curl."
      ensure_tachyon_dependency curl || exit 1
      _fetcher=curl
    else
      warn "curl не получил установщик и с jsDelivr. Переключаюсь на wget."
      _fetcher=wget
    fi
    download_tachyon_script "$_fetcher" "$_url" "$_mirror" "$_installer" ||
      die "Не удалось скачать установщик Tachyon."
  fi

  (cd /opt/tmp && sh "$_installer" --platform entware --root /opt \
    --edition "$_edition" --channel "$_channel" --yes "$@") < "$TTY" > "$TTY" 2>&1
  _rc=$?
  if [ "$_rc" -ne 0 ]; then
    err "Установщик Tachyon завершился с кодом $_rc."
  fi
  exit "$_rc"
)

# Entware публикует базовую архитектуру и может дополнительно объявлять вариант _kn.
package_architecture() {
  opkg print-architecture | awk '
    $1 == "arch" {
      sub(/_kn$/, "", $2)
      if ($2 ~ /^(mipsel-3[.]4|mips-3[.]4|aarch64-3[.]10)$/) { print $2; exit }
    }'
}

run_neo_installer() (
  [ "$(id -u)" -eq 0 ] || die "Запусти хелпер из Entware SSH под root."
  command -v wget >/dev/null 2>&1 || die "Нужен wget: opkg install wget-ssl ca-bundle ca-certificates"
  _arch="$(package_architecture)"
  case "$_arch" in
    mipsel-3.4) _feed_path=mipselsf-k3.4 ;;
    mips-3.4) _feed_path=mipssf-k3.4 ;;
    aarch64-3.10) _feed_path=aarch64-k3.10 ;;
    *) die "Архитектура Entware для HydraRoute Neo не определена." ;;
  esac

  info "--- Установка HydraRoute Neo ---"
  info "Требования Neo: KeeneticOS новее 4.3.6 и компонент Xtables-addons для Netfilter."
  _installer="$(mktemp /tmp/keenetic-neo.XXXXXX)" || die "Не удалось создать временный файл."
  trap 'rm -f "$_installer"' 0
  trap 'exit 1' HUP INT TERM
  _primary="https://ground-zerro.github.io/release/keenetic"
  _mirror="https://git.zerrolabs.org/Ground-Zerro/release"

  select_neo_mirror() {
    warn "Переключаюсь на Zerrolabs."
    feed_has_package "$_mirror/pages/keenetic/$_feed_path" hrneo &&
      download_script "$_mirror/refs/heads/main/keenetic/install-neo-ru.sh" "$_installer" ||
      die "Не удалось получить установщик или индекс пакетов Neo с Zerrolabs."
  }
  install_neo_packages() {
    LOGNAME=root sh "$_installer" < "$TTY" > "$TTY" 2>&1 &&
      package_installed hrneo && package_installed hrweb && package_installed hrdns
  }

  info "Проверяю GitHub Pages и скачиваю установщик Neo..."
  if feed_has_package "$_primary/$_feed_path" hrneo &&
     download_script "$_primary/install-neo.sh" "$_installer"; then
    if ! install_neo_packages; then
      warn "Установка Neo с GitHub Pages не завершилась. Проверяю запасной источник."
      select_neo_mirror
      install_neo_packages || die "Установка Neo с Zerrolabs не завершилась. Проверь вывод opkg."
    fi
  else
    select_neo_mirror
    install_neo_packages || die "Установка Neo с Zerrolabs не завершилась. Проверь вывод opkg."
  fi

  pidof hrneo >/dev/null 2>&1 || die "Пакеты установлены, но служба hrneo не запущена. Проверь neo status и компоненты Keenetic."
  ok "HydraRoute Neo запущен. Веб-панель HRweb: http://<IP роутера>:2000/"
)

install_awg_from_release() (
  _arch="$1"
  _temp="$(mktemp -d /tmp/keenetic-awg.XXXXXX)" || die "Не удалось создать временную папку."
  trap 'rm -rf "$_temp"' 0
  trap 'exit 1' HUP INT TERM
  _project="hoaxisr/awg-manager"
  download_file "https://api.github.com/repos/$_project/releases/latest" "$_temp/release.json" ||
    die "Не удалось получить стабильный релиз AWG Manager с GitHub."
  _version="$(sed -n 's/^[[:space:]]*"tag_name":[[:space:]]*"v\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)".*/\1/p' "$_temp/release.json" | head -n 1)"
  [ -n "$_version" ] || die "Не удалось определить версию стабильного релиза AWG Manager."
  _asset="awg-manager_${_version}_${_arch}-kn.ipk"
  download_file "https://github.com/$_project/releases/download/v$_version/$_asset" "$_temp/$_asset" ||
    die "Не удалось скачать пакет $_asset с GitHub."
  opkg update || warn "Не все индексы обновились. Пробую установить пакет из GitHub."
  opkg install "$_temp/$_asset" || die "opkg не смог установить резервный пакет AWG Manager."
)

run_awg_installer() (
  [ "$(id -u)" -eq 0 ] || die "Запусти хелпер из Entware SSH под root."
  command -v wget >/dev/null 2>&1 || die "Нужен wget: opkg install wget-ssl ca-bundle ca-certificates"
  _arch="$(package_architecture)"
  [ -n "$_arch" ] || die "Архитектура Entware для AWG Manager не определена."
  _feed="https://repo.hoaxisr.ru/${_arch%-*}-k${_arch##*-}"
  _config="/opt/etc/opkg/awg_manager.conf"
  info "--- Установка AWG Manager ---"
  info "Для AWG Manager нужен компонент WireGuard. Для sing-box нужна Entware на USB."

  if feed_has_package "$_feed" awg-manager; then
    mkdir -p /opt/etc/opkg || die "Не удалось создать /opt/etc/opkg."
    printf 'src/gz hoaxisr %s\n' "$_feed" > "$_config" || die "Не удалось записать $_config."
    opkg update || warn "Не все индексы обновились. Пробую установить AWG Manager."
    if ! opkg install awg-manager; then
      warn "Не удалось установить AWG Manager из репозитория. Пробую пакет из GitHub Releases."
      install_awg_from_release "$_arch" || exit $?
    fi
  else
    warn "Репозиторий AWG Manager недоступен. Пробую пакет из GitHub Releases."
    install_awg_from_release "$_arch" || exit $?
  fi

  package_installed awg-manager || die "Пакет awg-manager отсутствует после установки."
  if ! pidof awg-manager >/dev/null 2>&1; then
    /opt/etc/init.d/S99awg-manager start && pidof awg-manager >/dev/null 2>&1 ||
      die "AWG Manager установлен, но служба не запустилась."
  fi
  _port="$(sed -n 's/.*"port"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' /opt/etc/awg-manager/settings.json 2>/dev/null | head -n 1)"
  ok "AWG Manager запущен. Веб-панель: http://<IP роутера>:${_port:-2222}/"
)

choose_program() {
  printf '\n%s%s%s\n' "$C_C" "$1" "$C_0"
  echo "  1) Tachyon"
  echo "  2) XKeen (Mihomo / Clash)"
  echo "  3) HydraRoute Neo"
  echo "  4) AWG Manager"
  echo "  0) Назад"
  echo "  q) Выход"
}

choose_tachyon() {
  TACHYON_TAG=""
  while :; do
    printf '\n%sTachyon — выбери редакцию%s\n' "$C_C" "$C_0"
    echo "  1) Full (по умолчанию)"
    echo "  2) Light"
    echo "  0) Назад"
    echo "  q) Выход"
    TACHYON_CHOICE="$(ask "Номер (1/2/0/q, Enter — Full): ")" || exit 0
    case "$TACHYON_CHOICE" in
      1|"") TACHYON_EDITION=full ;;
      2) TACHYON_EDITION=light ;;
      0) return 1 ;;
      q|Q) exit 0 ;;
      *) warn "Некорректный выбор: $TACHYON_CHOICE"; continue ;;
    esac

    while :; do
      printf '\n%sTachyon — выбери выпуск%s\n' "$C_C" "$C_0"
      echo "  1) Stable — только стабильные выпуски (по умолчанию)"
      echo "  2) Beta / RC — включая предварительные выпуски"
      echo "  3) Auto — предварительный выпуск, если стабильного нет"
      echo "  4) Указать версию 2.x вручную"
      echo "  0) Назад"
      echo "  q) Выход"
      TACHYON_CHOICE="$(ask "Номер (1/2/3/4/0/q, Enter — Stable): ")" || exit 0
      case "$TACHYON_CHOICE" in
        1|"") TACHYON_CHANNEL=stable; return 0 ;;
        2) TACHYON_CHANNEL=beta; return 0 ;;
        3) TACHYON_CHANNEL=auto; return 0 ;;
        4)
          while :; do
            TACHYON_TAG="$(ask "Тег релиза (например, v2.0.0, 0 — назад, q — выход): ")" || exit 0
            case "$TACHYON_TAG" in
              0) TACHYON_TAG=""; break ;;
              q|Q) exit 0 ;;
            esac
            if printf '%s\n' "$TACHYON_TAG" | grep -Eq '^v2\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?$'; then
              TACHYON_CHANNEL=auto
              return 0
            fi
            warn "Укажи тег в формате v2.0.0 или v2.0.0-rc.11."
          done
          ;;
        0) break ;;
        q|Q) exit 0 ;;
        *) warn "Некорректный выбор: $TACHYON_CHOICE" ;;
      esac
    done
  done
}
# ----------------------------------------------------------------------------
# Точка входа
# ----------------------------------------------------------------------------
echo
info "=== router-setup: настройка Entware на Keenetic / Netcraze ==="
echo
# Проверки окружения
[ -d /opt ] || die "Каталог /opt не найден. Entware не установлен?"
command -v opkg >/dev/null 2>&1 || die "opkg не найден. Сначала установи Entware."
ARCH="$(opkg print-architecture 2>/dev/null | grep -v '^arch all' | awk '{print $2}' | head -n1)"
[ -n "$ARCH" ] && ok "Entware на месте, арка: $ARCH" || ok "Entware на месте."
while :; do
  printf '\n%sЧто делаем?%s\n' "$C_C" "$C_0"
  echo "  1) Полная настройка — swap, пакеты и установка программы"
  echo "  2) Только установка программы — без настройки swap"
  echo "  3) Обслуживание — swap и SSH-222"
  echo "  0) Назад в консоль"
  echo "  q) Выход"
  CHOICE="$(ask "Номер (1/2/3/0/q): ")" || exit 0
  case "$CHOICE" in
    1|2)
      while :; do
        if [ "$CHOICE" = 1 ]; then
          choose_program "Полная настройка — выбери программу"
        else
          choose_program "Только установка — выбери программу"
        fi
        PROGRAM="$(ask "Номер (1/2/3/4/0/q): ")" || exit 0
        set --
        case "$PROGRAM" in
          1)
            choose_tachyon || continue
            INSTALL=run_tachyon_installer
            set -- "$TACHYON_EDITION" "$TACHYON_CHANNEL"
            [ -z "$TACHYON_TAG" ] || set -- "$@" --tag "$TACHYON_TAG"
            ;;
          2) INSTALL=mode_xkeen_only ;;
          3) INSTALL=run_neo_installer ;;
          4) INSTALL=run_awg_installer ;;
          0) break ;;
          q|Q) exit 0 ;;
          *) warn "Некорректный выбор: $PROGRAM"; continue ;;
        esac
        case "$CHOICE:$PROGRAM" in
          1:2) mode_xkeen_full ;;
          1:*) install_with_swap "$INSTALL" "$@" ;;
          *) "$INSTALL" "$@" ;;
        esac
        exit $?
      done
      ;;
    3)
      while :; do
        echo
        echo "Обслуживание"
        echo "  1) Настроить swap (например, после восстановления флешки)"
        echo "  2) Исправить запуск SSH-222 (Dropbear)"
        echo "  0) Назад"
        echo "  q) Выход"
        SERVICE="$(ask "Номер (1/2/0/q): ")" || exit 0
        case "$SERVICE" in
          1) mode_swap_only; exit $? ;;
          2) mode_dropbear_only; exit $? ;;
          0) break ;;
          q|Q) exit 0 ;;
          *) warn "Некорректный выбор: $SERVICE" ;;
        esac
      done
      ;;
    0|q|Q) info "Выход."; exit 0 ;;
    *) warn "Некорректный выбор: $CHOICE" ;;
  esac
done
