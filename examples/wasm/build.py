#!/usr/bin/env python3
"""Rebuild the checked-in freestanding module and its reproducible import ZIP."""

import argparse
import hashlib
import io
from pathlib import Path
import shutil
import subprocess
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parent
CATALOG = ROOT / "catalog"
MODULE = CATALOG / "main.wasm"
PACKAGE = ROOT / "example.wasm.catalog-1.0.0.zip"
ZIG_VERSION = "0.13.0"


def archive(module):
    # Stored entries avoid differences between zlib versions; both files are tiny.
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as z:
        for name, content in [("manifest.json", (CATALOG / "manifest.json").read_bytes()),
                              ("main.wasm", module)]:
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            z.writestr(info, content, compress_type=zipfile.ZIP_STORED)
    return data.getvalue()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zig", default="zig", help="Zig 0.13.0 executable (default: zig on PATH)")
    parser.add_argument("--check", action="store_true", help="rebuild and compare; do not overwrite")
    args = parser.parse_args()
    executable = shutil.which(args.zig)
    if executable is None:
        parser.error(f"Zig {ZIG_VERSION} not found; add it to PATH or pass --zig <executable>")
    zig = str(Path(executable).resolve())  # Also accept --zig paths relative to the caller.
    version = subprocess.check_output([zig, "version"], text=True).strip()
    if version != ZIG_VERSION:
        parser.error(f"expected Zig {ZIG_VERSION}, got {version}")

    with tempfile.TemporaryDirectory(prefix="lazer-wasm-") as temp:
        tmp = Path(temp)
        subprocess.run([
            zig, "build-exe", str(CATALOG / "main.zig"), "-target", "wasm32-freestanding",
            "-mcpu=mvp", "-O", "ReleaseSmall", "-fno-entry", "-fstrip", "--export-memory",
            "--export=lazer_alloc", "--export=lazer_call", "--export=lazer_result_len",
            "--stack", "131072", "--initial-memory=1048576", "--max-memory=1048576",
            "--cache-dir", str(tmp / "cache"), "-femit-bin=main.wasm",
        ], check=True, cwd=tmp)
        module = (tmp / "main.wasm").read_bytes()

    for path, content in [(MODULE, module), (PACKAGE, archive(module))]:
        if args.check:
            if not path.is_file() or path.read_bytes() != content:
                raise SystemExit(f"Not reproducible: {path.relative_to(ROOT)}")
        else:
            path.write_bytes(content)
        print(f"{hashlib.sha256(content).hexdigest()}  {path.relative_to(ROOT).as_posix()}")


if __name__ == "__main__":
    main()
