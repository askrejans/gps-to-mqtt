#!/usr/bin/env python3
"""Print the licence texts of every crate linked into the program for one target.

Usage: third_party_licenses.py <target-triple> [features]
"""
import json
from pathlib import Path
import re
import subprocess
import sys

LICENCE_FILE = re.compile(r"(licen[cs]e|copying|notice|copyright|unlicense|authors)", re.I)


def main() -> None:
    triple = sys.argv[1]
    features = sys.argv[2] if len(sys.argv) > 2 else ""
    command = ["cargo", "metadata", "--locked", "--format-version", "1", "--filter-platform", triple]
    if features:
        command += ["--features", features]
    data = json.loads(subprocess.check_output(command))
    packages = {package["id"]: package for package in data["packages"]}
    nodes = {node["id"]: node for node in data["resolve"]["nodes"]}

    # Follow normal and build dependencies: build scripts can link native code.
    pending, linked = [data["resolve"]["root"]], set()
    while pending:
        current = pending.pop()
        if current in linked:
            continue
        linked.add(current)
        for dependency in nodes[current]["deps"]:
            if any(kind["kind"] != "dev" for kind in dependency["dep_kinds"]):
                pending.append(dependency["pkg"])
    linked.discard(data["resolve"]["root"])

    texts: dict[str, list[str]] = {}
    missing = []
    for package in sorted((packages[name] for name in linked), key=lambda p: (p["name"], p["version"])):
        folder = Path(package["manifest_path"]).parent
        title = f'{package["name"]} {package["version"]}'
        # Crates that omit their licence text can have a reviewed copy here.
        override = Path("licenses/overrides") / f'{package["name"]}-{package["version"]}'
        # The second level holds bundled C sources (OpenSSL, AWS-LC, Paho, D-Bus).
        files = sorted(f for place in (folder, override) for pattern in ("*", "*/*") for f in place.glob(pattern)
                       if f.is_file() and (LICENCE_FILE.match(f.name) or f.name in ("edl-v10", "epl-v20"))
                       and f.suffix.lower() not in (".rs", ".toml", ".html", ".json", ".py", ".pl"))
        if not files:
            missing.append(f'{title}: {package["license"]} — {package["repository"] or "crates.io"}')
        for file in files:
            texts.setdefault(file.read_text(errors="replace").strip(), []).append(title)

    print(f"Third-party software in this program ({len(linked)} crates, {triple})\n")
    if missing:
        print("Crates published without a separate licence file (SPDX identifier and source):")
        print("\n".join("  " + line for line in missing))
    for text, users in texts.items():
        print("\n" + "=" * 78)
        print("Used by: " + ", ".join(dict.fromkeys(users)) + "\n")
        print(text)


if __name__ == "__main__":
    main()
