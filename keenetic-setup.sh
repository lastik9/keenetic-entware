#!/bin/sh
# Запуск меню на Keenetic после установки Entware.

retry() { "$@" || { sleep 5; "$@"; } || { sleep 10; "$@"; }; }
mirror_curl() {
  echo 'Entware: переключаю загрузку curl на зеркало BFSU...'
  mkdir "$workdir/lists" &&
    awk -v lists="$workdir/lists" '
      $1 == "lists_dir" || ($1 == "option" && $2 == "lists_dir") { next }
      $1 == "src/gz" || $1 == "src" {
        changed += sub(/^https?:\/\/bin[.]entware[.]net\//, "http://mirrors.bfsu.edu.cn/entware/", $3)
      }
      { print }
      END { if (!changed) exit 1; print "lists_dir ext " lists }
    ' /opt/etc/opkg.conf > "$workdir/opkg.conf" &&
    retry opkg -f "$workdir/opkg.conf" update &&
    retry opkg -f "$workdir/opkg.conf" install curl
}

workdir=$(mktemp -d /tmp/keenetic-setup.XXXXXX) || exit 1
trap 'rm -rf "$workdir"' 0
trap 'exit 1' HUP INT TERM

if ! command -v curl >/dev/null 2>&1; then
  if ! { (retry opkg update && retry opkg install curl) || mirror_curl; }; then
    echo 'Не удалось установить curl. Проверь доступ к основному репозиторию Entware и зеркалу BFSU.' >&2
    exit 1
  fi
fi

url=https://raw.githubusercontent.com/lastik9/keenetic-entware/main/router-setup.sh
if ! curl -fsSL --connect-timeout 10 --max-time 120 --retry 2 -o "$workdir/router-setup.sh" "$url"; then
  echo 'Не удалось скачать меню с GitHub.' >&2
  exit 1
fi

[ -s "$workdir/router-setup.sh" ] && sh -n "$workdir/router-setup.sh" &&
  sh "$workdir/router-setup.sh"
