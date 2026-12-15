#!/usr/bin/env python3
"""Verify the mobile core snapshot used by the standalone Phone build."""

import hashlib
import json
from pathlib import Path


def main():
    vendor = Path(__file__).resolve().parent
    root = vendor.parent
    manifest = json.loads((vendor / "mobile-core.lock.json").read_text())
    differences = []
    for name, expected in manifest["files"].items():
        path = root / name
        if not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            differences.append(name)
    if differences:
        raise SystemExit("Mobile core differs from the pinned snapshot:\n" + "\n".join(differences))
    print(f"Verified {len(manifest['files'])} mobile core files from {manifest['sourceCommit'][:12]}")


if __name__ == "__main__":
    main()
