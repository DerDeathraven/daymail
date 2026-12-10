#!/usr/bin/env python3
"""Export an explicitly reviewed source snapshot without Git history or local state."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[1]


def git_paths(*args):
    output = subprocess.check_output(["git", "ls-files", "-z", *args], cwd=ROOT)
    return {os.fsdecode(name) for name in output.split(b"\0") if name}


def candidates():
    ignored_tracked = git_paths("--cached", "--ignored", "--exclude-standard")
    if ignored_tracked:
        raise ValueError(f"{len(ignored_tracked)} tracked file(s) match local ignore rules; review the index first")
    return git_paths("--cached", "--others", "--exclude-standard")


def contents(name):
    path = ROOT / name
    if path.resolve() != path or not path.is_file():
        raise ValueError(f"Expected a regular source file at {name!r}")
    mode = 0o755 if path.stat().st_mode & 0o111 else 0o644
    data = path.read_bytes()
    return data, {"mode": mode, "sha256": hashlib.sha256(data).hexdigest()}


def inventory(names):
    return {name: contents(name)[1] for name in sorted(names) if (ROOT / name).exists()}


def export(manifest, output, names):
    if not manifest or not isinstance(manifest, dict):
        raise ValueError("The reviewed inventory must contain at least one source file")
    if set(manifest) - names:
        raise ValueError("The inventory references files outside the current Git publication candidates")
    output = output.resolve()
    if output.is_relative_to(ROOT) and not output.is_relative_to(ROOT / "build"):
        raise ValueError("Write the archive inside build/ or outside the checkout")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=output.parent, delete=False) as f:
        temporary = Path(f.name)
    try:
        with zipfile.ZipFile(temporary, "w") as archive:
            for name in sorted(manifest):
                data, details = contents(name)
                if details != manifest[name]:
                    raise ValueError(f"Source changed after inventory review: {name!r}")
                entry = zipfile.ZipInfo("Daymail/" + name)
                entry.create_system = 3
                entry.external_attr = (stat.S_IFREG | details["mode"]) << 16
                archive.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED)
        temporary.replace(output)
    finally:
        temporary.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("inventory", help="print candidate paths, modes and SHA-256 digests as JSON")
    zipper = commands.add_parser("export", help="create a ZIP from a reviewed inventory")
    zipper.add_argument("inventory", type=Path)
    zipper.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        names = candidates()
        if args.command == "inventory":
            print(json.dumps(inventory(names), indent=2))
        else:
            export(json.loads(args.inventory.read_text()), args.output, names)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
