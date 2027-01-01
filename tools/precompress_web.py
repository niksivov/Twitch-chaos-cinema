"""Create deterministic gzip copies of the Godot web build's text assets.

Run after ``Godot --export-release "Web" ``::

    python tools/precompress_web.py

The server (``server.app.PrecompressedStaticFiles``) negotiates these
``*.gz`` twins via ``Accept-Encoding: gzip``. ``index.pck`` is skipped on
purpose: it is packed with lossy-compressed textures and barely compresses.
"""
from __future__ import annotations

import gzip
from pathlib import Path

WEB_DIR = Path(__file__).resolve().parent.parent / "web_build"
COMPRESSIBLE_EXTENSIONS = {".html", ".js", ".wasm", ".json", ".css", ".svg"}
COMPRESS_LEVEL = 9


def main() -> int:
    if not WEB_DIR.is_dir():
        print(f"web build directory not found: {WEB_DIR}")
        return 1
    sources = sorted(
        p
        for p in WEB_DIR.iterdir()
        if p.is_file()
        and p.suffix.lower() in COMPRESSIBLE_EXTENSIONS
        and not p.name.endswith(".gz")
    )
    expected = {p.name + ".gz" for p in sources}
    for stale in WEB_DIR.glob("*.gz"):
        if stale.name not in expected:
            stale.unlink()
    total_src = 0
    total_gz = 0
    for src in sources:
        data = src.read_bytes()
        compressed = gzip.compress(data, compresslevel=COMPRESS_LEVEL, mtime=0)
        dst = src.with_name(src.name + ".gz")
        dst.write_bytes(compressed)
        total_src += len(data)
        total_gz += len(compressed)
        ratio = len(compressed) / len(data) * 100 if data else 0.0
        print(f"{src.name}: {len(data):,} -> {len(compressed):,} ({ratio:.1f}%)")
    print(f"total: {total_src:,} -> {total_gz:,} ({len(sources)} files)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
