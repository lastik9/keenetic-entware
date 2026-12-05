#!/usr/bin/env python3
"""Compare the active offline release with upstream Entware feeds."""

import gzip
import hashlib
import io
import re
import subprocess
import tarfile
from pathlib import Path
from tempfile import TemporaryDirectory


FEEDS = {
    "mipsel": "mipselsf-k3.4",
    "mips": "mipssf-k3.4",
    "aarch64": "aarch64-k3.10",
}


def fetch(url):
    with TemporaryDirectory() as workdir:
        target = Path(workdir) / "download"
        subprocess.run([
            "curl", "--fail", "--silent", "--show-error", "--location", "--http1.1",
            "--retry", "4", "--retry-all-errors", "--connect-timeout", "10",
            "--max-time", "50", "--output", str(target), url,
        ], check=True)
        return target.read_bytes()


def packages(index):
    result = {}
    for entry in index.decode().strip().split("\n\n"):
        fields = dict(line.split(": ", 1) for line in entry.splitlines()
                      if re.match(r"^[A-Za-z0-9-]+: ", line))
        result[fields["Package"]] = fields
    return result


def compare_feed(bundled, upstream):
    changes = []
    for name, old in sorted(bundled.items()):
        new = upstream.get(name)
        if new is None:
            changes.append(f"| `{name}` | `{old['Version']}` | Нет в текущем индексе |")
        elif new["Version"] != old["Version"]:
            changes.append(f"| `{name}` | `{old['Version']}` | `{new['Version']}` |")
        elif new.get("SHA256sum") != old.get("SHA256sum"):
            changes.append(f"| `{name}` | `{old['Version']}` | Та же версия, другой SHA-256 |")
    return changes


def main():
    root = Path(__file__).resolve().parent
    prepare = (root / "prepare.sh").read_text()
    release = re.search(r"^INSTALLER_RELEASE=(https://\S+)$", prepare, re.M)[1]
    pinned_base = re.search(r"/necronicle/entware-offline/releases/download/([^/]+)/",
                            (root / "build-offline.sh").read_text())[1]
    latest_base = subprocess.check_output([
        "gh", "api", "repos/necronicle/entware-offline/releases/latest", "--jq", ".tag_name",
    ], text=True).strip()

    report = ["# Проверка офлайн-установщиков Entware", ""]
    report.append(f"Активная сборка: `{release.rsplit('/', 1)[-1]}`.")
    report.append(f"Базовый архив: `{pinned_base}`. Последний выпуск источника: `{latest_base}`.")
    changes_found = latest_base != pinned_base
    if changes_found:
        report.extend(["", "## Отличия в базовом выпуске", "",
                       "Проверьте новый выпуск базового архива перед пересборкой."])

    for arch, feed in FEEDS.items():
        name = f"{arch}-installer.tar.gz"
        archive = fetch(f"{release}/{name}")
        expected = re.search(rf"^  {arch}\) INSTALLER_SHA256=([a-f0-9]{{64}})",
                             prepare, re.M)[1]
        if hashlib.sha256(archive).hexdigest() != expected:
            raise ValueError(f"{name}: SHA-256 does not match prepare.sh")
        with tarfile.open(fileobj=io.BytesIO(archive), mode="r:gz") as bundle:
            for channel, suffix in (("entware", ""), ("keendev", "/keenetic")):
                member = bundle.extractfile(f"./var/entware-offline/{channel}/Packages")
                if member is None:
                    raise ValueError(f"{name}: missing {channel} index")
                bundled = packages(member.read())
                upstream = packages(gzip.decompress(
                    fetch(f"https://bin.entware.net/{feed}{suffix}/Packages.gz")))
                changes = compare_feed(bundled, upstream)
                if changes:
                    changes_found = True
                    report.extend(["", f"## Отличия для {arch} ({channel})", "",
                                   "| Пакет | В архиве | В Entware |",
                                   "| --- | --- | --- |", *changes])
    if not changes_found:
        report.extend(["", "Отличий в пакетах и базовом выпуске нет."])
    print("\n".join(report))


if __name__ == "__main__":
    main()
