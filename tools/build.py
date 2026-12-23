"""Build the standalone OpenWrt installer without accessing a router or the network."""
import argparse
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"


def build():
    parts = []
    used = set()
    for line in (SRC / "installer.in").read_text().splitlines(keepends=True):
        if not line.startswith("# @include "):
            parts.append(line)
            continue
        name = line.split()[2]
        path = SRC / name
        if not re.fullmatch(r"[a-z]+/[a-z-]+(?:\.[a-z]+)?", name) or path in used or path.is_symlink():
            raise ValueError(f"Invalid module {name}")
        used.add(path)
        module = path.read_text()
        delimiter = parts[-1].strip().split("<<")[-1].strip("'")
        if not module.endswith("\n") or delimiter in module.splitlines():
            raise ValueError(f"Invalid heredoc in {name}")
        if module.startswith("#!/bin/sh"):
            subprocess.run(["sh", "-n"], input=module, text=True, check=True)
        parts.append(module)
    if used != {p for p in SRC.glob("*/*") if p.is_file()}:
        raise ValueError("Unexpected or missing module")
    result = "".join(parts).encode()
    subprocess.run(["sh", "-n"], input=result, check=True)
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    target = ROOT / "install.sh"
    data = build()
    if args.check:
        if data != target.read_bytes():
            raise SystemExit("install.sh is out of sync with src/")
    else:
        target.write_bytes(data)
