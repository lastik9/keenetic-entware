#!/usr/bin/env python3
"""Refresh both local package feeds inside an extracted Keenetic installer."""

import gzip
import hashlib
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


def download(url, destination):
    subprocess.run([
        "curl", "--http1.1", "--fail", "--silent", "--show-error", "--location",
        "--retry", "5", "--retry-all-errors", "--connect-timeout", "10",
        "--max-time", "90", "--output", str(destination), url,
    ], check=True)


def read_index(content):
    result = {}
    for stanza in re.split(r"\n\n+", content.strip()):
        fields = dict(line.split(": ", 1) for line in stanza.splitlines()
                      if re.match(r"^[A-Za-z0-9-]+: ", line))
        result.setdefault(fields["Package"], []).append((fields, stanza))
    return result


def dependencies(fields):
    for dependency in fields.get("Depends", "").split(","):
        dependency = dependency.strip()
        if not dependency:
            continue
        if not re.fullmatch(r"[a-zA-Z0-9.+_-]+", dependency):
            raise ValueError(f"{fields['Package']}: unsupported dependency {dependency!r}")
        yield dependency


def verify(path, expected):
    return path.is_file() and hashlib.sha256(path.read_bytes()).hexdigest() == expected


def refresh(root, base, abi):
    installer = root / "bin/install"
    original = installer.read_text()
    updated, count = re.subn(r"^(for ipk in .* curl ca-bundle)$", r"\1 ipset", original, flags=re.M)
    if count != 1:
        raise ValueError("Unexpected package list in bin/install")
    initial = re.search(r"^for ipk in (.+)$", updated, re.M)[1].split()
    if [name for name in initial if not re.fullmatch(r"[a-zA-Z0-9.+_-]+", name)]:
        raise ValueError("Unexpected package name in bin/install")

    feeds = {"entware": base, "keendev": f"{base}/keenetic"}
    feed_root = root / "var/entware-offline"
    candidates = {}
    for channel, url in feeds.items():
        dest = feed_root / channel / "Packages.gz"
        download(f"{url}/Packages.gz", dest)
        for name, records in read_index(gzip.decompress(dest.read_bytes()).decode()).items():
            for fields, stanza in records:
                architecture = fields["Architecture"]
                if architecture in {"all", abi, f"{abi}_kn"}:
                    candidates.setdefault(name, []).append((channel, fields, stanza))

    selected = {}
    pending = initial[:]
    while pending:
        name = pending.pop()
        if name in selected:
            continue
        matches = candidates.get(name, [])
        # The Keenetic feed may provide a higher-priority build of an Entware package.
        kn_matches = [record for record in matches if record[1]["Architecture"] == f"{abi}_kn"]
        matches = kn_matches or matches
        if len(matches) != 1:
            raise ValueError(f"{abi}: expected one package for {name}, found {len(matches)}")
        selected[name] = matches[0]
        pending.extend(dependencies(matches[0][1]))

    def cache_package(record):
        channel, fields, _ = record
        filename = fields["Filename"]
        expected = fields["SHA256sum"]
        if not re.fullmatch(r"[a-zA-Z0-9.+_~%-]+\.ipk", filename) or not re.fullmatch(r"[a-f0-9]{64}", expected):
            raise ValueError(f"Invalid file metadata for {fields['Package']}")
        source = feed_root / channel / filename
        if not verify(source, expected):
            download(f"{feeds[channel]}/{filename}", source)
        if not verify(source, expected):
            raise ValueError(f"SHA-256 mismatch: {filename}")

    with ThreadPoolExecutor(max_workers=4) as executor:
        list(executor.map(cache_package, selected.values()))

    for channel in feeds:
        feed = feed_root / channel
        records = [record for _, record in sorted(selected.items()) if record[0] == channel]
        filenames = {fields["Filename"] for _, fields, _ in records}
        for path in feed.glob("*.ipk"):
            if path.name not in filenames:
                path.unlink()
        index = "\n\n".join(stanza for _, _, stanza in records) + "\n\n"
        (feed / "Packages").write_text(index)
        with (feed / "Packages.gz").open("wb") as stream:
            stream.write(gzip.compress(index.encode(), mtime=0))
        print(f"{abi}: {channel}, {len(records)} verified packages", flush=True)

    installer.write_text(updated)


if __name__ == "__main__":
    refresh(Path(sys.argv[1]), sys.argv[2], sys.argv[3])
