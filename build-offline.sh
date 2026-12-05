#!/usr/bin/env bash
# Build the Entware archives uploaded to the GitHub release.
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "Usage: bash build-offline.sh OUTPUT_DIR [UPSTREAM_ARCHIVE_DIR]" >&2
  exit 1
fi
output="$1"
upstream="${2:-}"
mkdir -p "$output"
output=$(cd "$output" && pwd)
WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

bundle_ipset() (
  set -e
  local archive="$1" base="$2" abi="$3" root feed package index metadata filename expected actual
  root=$(mktemp -d "$WORKDIR/offline.XXXXXX")
  tar -xzpf "$archive" -C "$root"
  feed="$root/var/entware-offline/entware"
  index="$WORKDIR/ipset-Packages"
  curl -fsSL --retry 3 -o "$index.gz" "$base/Packages.gz"
  gzip -dc "$index.gz" > "$index"
  for package in libmnl libipset ipset; do
    metadata=$(awk -v package="$package" '
      BEGIN { RS=""; FS="\n" }
      $1 == "Package: " package { print; exit }
    ' "$index")
    filename=$(printf '%s\n' "$metadata" | awk '/^Filename: / { print $2 }')
    expected=$(printf '%s\n' "$metadata" | awk '/^SHA256sum: / { print $2 }')
    [[ "$filename" == "${package}_"*"_${abi}.ipk" && "$filename" != */* ]]
    [[ "$expected" =~ ^[0-9a-f]{64}$ ]]
    curl -fsSL --retry 3 -o "$feed/$filename" "$base/$filename"
    actual=$(shasum -a 256 "$feed/$filename")
    [[ "${actual%% *}" == "$expected" ]]
    printf '\n%s\n\n' "$metadata" >> "$feed/Packages"
  done
  gzip -c "$feed/Packages" > "$feed/Packages.gz"
  grep -q '^for ipk in .* curl ca-bundle$' "$root/bin/install"
  sed 's/^\(for ipk in .* curl ca-bundle\)$/\1 ipset/' "$root/bin/install" > "$WORKDIR/install-ipset"
  cat "$WORKDIR/install-ipset" > "$root/bin/install"
  # Match the original installer format for Keenetic's npkg extractor.
  if tar --version | grep -q '^bsdtar'; then
    COPYFILE_DISABLE=1 tar --format gnutar --uid 0 --gid 0 --uname root --gname root \
      -czf "$archive.new" -C "$root" .
  else
    tar --format=gnu --owner=root:0 --group=root:0 -czf "$archive.new" -C "$root" .
  fi
  mv "$archive.new" "$archive"
)

build_archive() {
  local arch="$1" feed="$2" abi="$3" sha256="$4" name archive actual
  name="$arch-installer.tar.gz"
  archive="$WORKDIR/$name"
  if [[ -n "$upstream" ]]; then
    cp "$upstream/$name" "$archive"
  else
    curl -fsSL --retry 5 -o "$archive" \
      "https://github.com/necronicle/entware-offline/releases/download/2026-10-14-2/$name"
  fi
  actual=$(shasum -a 256 "$archive")
  if [[ "${actual%% *}" != "$sha256" ]]; then
    echo "SHA-256 mismatch: $name" >&2
    exit 1
  fi
  bundle_ipset "$archive" "https://bin.entware.net/$feed" "$abi"
  mv "$archive" "$output/$name"
}

build_archive mipsel mipselsf-k3.4 mipsel-3.4 ab62bf270cbaeac5566059e2e6534ccc578fd5c5056ca24950a6d61bef950b77
build_archive mips mipssf-k3.4 mips-3.4 6f13b3170a2761bd2db55e44ded3cf04bb9ef768f84083f7632ab95b57bcf3fe
build_archive aarch64 aarch64-k3.10 aarch64-3.10 75a20cdb727792208c4c323c2411b4bd3a72f863b20c1b1b52316303509c500a

(cd "$output" && shasum -a 256 mipsel-installer.tar.gz mips-installer.tar.gz aarch64-installer.tar.gz > SHA256SUMS)
