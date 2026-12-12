#!/usr/bin/env python3
"""
VD-KeyVault Flashable Module Packager & Integrity Verifier.

Builds a clean, deterministic KernelSU / APatch / Magisk flashable module zip
(`dist/VD-KeyVault-<version>-arm64-v8a.zip`) together with:
  - Internal `SHA256SUMS` manifest (verified on-device by `customize.sh`)
  - Sidecar `<zip>.sha256` checksum file for release download verification

Excludes repository-only directories (`tests/`, `docs/`, `.git/`, `.github/`,
`scripts/`, `dist/`) and enforces strict LF line endings, executable permissions,
required module file presence, and zero upstream `vdlu` artifacts.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import sys
import zipfile
from pathlib import Path
from typing import Iterable

FIXED_ZIP_TIME = (2026, 1, 1, 0, 0, 0)

TOP_LEVEL_FILES = (
    "module.prop",
    "customize.sh",
    "service.sh",
    "uninstall.sh",
    "sepolicy.rule",
    "LICENSE",
    "NOTICE",
)

TOP_LEVEL_DIRS = (
    "META-INF",
    "common",
    "webroot",
    "bin",
    "extras",
    "licenses",
)

REQUIRED_MODULE_PATHS = (
    "META-INF/com/google/android/update-binary",
    "META-INF/com/google/android/updater-script",
    "module.prop",
    "customize.sh",
    "service.sh",
    "uninstall.sh",
    "sepolicy.rule",
    "LICENSE",
    "NOTICE",
    "extras/PortableKeystore.apk",
    "bin/arm64-v8a/PROVENANCE.json",
    "bin/arm64-v8a/tar",
    "bin/arm64-v8a/zstd",
    "bin/arm64-v8a/gzip",
    "bin/arm64-v8a/sqlite3",
    "bin/arm64-v8a/jq",
    "bin/arm64-v8a/abx2xml",
    "bin/arm64-v8a/xml2abx",
    "bin/arm64-v8a/openssl",
    "common/vdkv-ctl.sh",
    "common/vdkv-jobs.sh",
    "common/vdkv-storage.sh",
    "common/vdkv-backup.sh",
    "common/vdkv-omk.sh",
    "common/vdkv-keyvault.sh",
    "webroot/index.html",
    "webroot/styles.css",
    "webroot/api.js",
    "webroot/app.js",
    "webroot/i18n/en.json",
    "webroot/i18n/ar.json",
)

FORBIDDEN_PREFIXES = (
    "tests/",
    "docs/",
    ".git/",
    ".github/",
    "scripts/",
    "dist/",
    "build/",
    "__pycache__/",
    "node_modules/",
)

FORBIDDEN_FILENAMES = {
    ".DS_Store",
    "Thumbs.db",
    ".gitignore",
    ".gitattributes",
    "README.md",
    "README.ar.md",
}

TEXT_EXTENSIONS = {
    ".sh",
    ".prop",
    ".rule",
    ".js",
    ".css",
    ".html",
    ".json",
    ".svg",
    ".txt",
}

TEXT_FILENAMES = {
    "update-binary",
    "updater-script",
    "LICENSE",
    "NOTICE",
    "SHA256SUMS",
}

STORED_EXTENSIONS = {
    ".apk",
    ".zip",
    ".zst",
    ".gz",
    ".png",
    ".woff2",
}


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_module_prop(prop_path: Path) -> dict[str, str]:
    if not prop_path.is_file():
        raise FileNotFoundError(f"Missing module.prop at {prop_path}")
    props: dict[str, str] = {}
    for line in prop_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        props[key.strip()] = val.strip()
    for req in ("id", "name", "version", "versionCode", "author"):
        if not props.get(req):
            raise ValueError(f"module.prop missing required field: {req}")
    return props


def is_text_relpath(rel_posix: str) -> bool:
    p = Path(rel_posix)
    return p.suffix.lower() in TEXT_EXTENSIONS or p.name in TEXT_FILENAMES


def is_executable_relpath(rel_posix: str) -> bool:
    if rel_posix == "META-INF/com/google/android/update-binary":
        return True
    if rel_posix.endswith(".sh"):
        return True
    if rel_posix.startswith("bin/arm64-v8a/"):
        name = Path(rel_posix).name
        if name.endswith((".json", ".txt", ".sha256")):
            return False
        return True
    return False


def is_forbidden_relpath(rel_posix: str) -> bool:
    low = rel_posix.lower()
    if "vdlu" in low:
        return True
    for pref in FORBIDDEN_PREFIXES:
        if rel_posix.startswith(pref) or f"/{pref}" in rel_posix:
            return True
    p = Path(rel_posix)
    if p.name in FORBIDDEN_FILENAMES or p.suffix in {".pyc", ".pyo", ".swp", ".tmp", ".bak"}:
        return True
    if rel_posix.startswith("/") or ".." in p.parts:
        return True
    return False


def collect_module_files(repo_root: Path) -> list[tuple[str, Path]]:
    """Collect and validate all runtime files to include in the flashable module zip."""
    entries: list[tuple[str, Path]] = []

    for fname in TOP_LEVEL_FILES:
        fpath = repo_root / fname
        if fpath.is_file():
            entries.append((fname, fpath))

    for dname in TOP_LEVEL_DIRS:
        dpath = repo_root / dname
        if not dpath.is_dir():
            continue
        for root, dirs, files in os.walk(dpath):
            dirs[:] = sorted(
                d for d in dirs if d not in {"__pycache__", ".git", "node_modules"}
            )
            for fname in sorted(files):
                fpath = Path(root) / fname
                rel_posix = fpath.relative_to(repo_root).as_posix()
                if is_forbidden_relpath(rel_posix):
                    raise ValueError(f"Forbidden file found in module tree: {rel_posix}")
                entries.append((rel_posix, fpath))

    entries.sort(key=lambda item: item[0])
    return entries


def validate_collected_files(entries: Iterable[tuple[str, Path]]) -> None:
    rel_map = dict(entries)

    missing = [req for req in REQUIRED_MODULE_PATHS if req not in rel_map]
    if missing:
        raise FileNotFoundError(
            "Missing required module files before packaging:\n  - "
            + "\n  - ".join(missing)
        )

    crlf_files: list[str] = []
    for rel_posix, fpath in rel_map.items():
        if is_forbidden_relpath(rel_posix):
            raise ValueError(f"Forbidden file detected: {rel_posix}")
        if is_text_relpath(rel_posix):
            raw = fpath.read_bytes()
            if b"\r\n" in raw or b"\r" in raw:
                crlf_files.append(rel_posix)

    if crlf_files:
        raise ValueError(
            "CRLF/CR line endings detected (Android shell/module files MUST be LF-only):\n  - "
            + "\n  - ".join(crlf_files)
        )


def build_sha256sums_manifest(entries: list[tuple[str, Path]]) -> bytes:
    """
    Generate root `SHA256SUMS` compatible with `customize.sh` flash verification.
    Excludes `META-INF/*` because Magisk/KernelSU/APatch do not extract `META-INF/`
    into `$MODPATH` during module installation.
    """
    lines: list[str] = []
    for rel_posix, fpath in entries:
        if rel_posix.startswith("META-INF/") or rel_posix == "SHA256SUMS":
            continue
        digest = sha256_file(fpath)
        lines.append(f"{digest}  {rel_posix}")
    return ("\n".join(lines) + "\n").encode("utf-8")


def write_zip_entry(
    zf: zipfile.ZipFile,
    arcname: str,
    data: bytes,
    executable: bool,
) -> None:
    zi = zipfile.ZipInfo(filename=arcname, date_time=FIXED_ZIP_TIME)
    zi.create_system = 3  # UNIX
    mode = 0o100755 if executable else 0o100644
    zi.external_attr = (mode & 0xFFFF) << 16
    ext = Path(arcname).suffix.lower()
    compress_type = (
        zipfile.ZIP_STORED if ext in STORED_EXTENSIONS else zipfile.ZIP_DEFLATED
    )
    zi.compress_type = compress_type
    if compress_type == zipfile.ZIP_DEFLATED:
        zf.writestr(zi, data, compress_type=compress_type, compresslevel=9)
    else:
        zf.writestr(zi, data, compress_type=compress_type)


def verify_zip(zip_path: Path, sidecar_path: Path | None = None) -> dict[str, int | str]:
    """Perform thorough structural, integrity, and security verification on built zip."""
    if not zip_path.is_file():
        raise FileNotFoundError(f"Zip archive not found: {zip_path}")

    with zipfile.ZipFile(zip_path, "r") as zf:
        bad_member = zf.testzip()
        if bad_member is not None:
            raise ValueError(f"Corrupted CRC in zip member: {bad_member}")

        names = zf.namelist()
        name_set = set(names)

        # 1. Check required files + SHA256SUMS
        missing = [req for req in REQUIRED_MODULE_PATHS if req not in name_set]
        if "SHA256SUMS" not in name_set:
            missing.append("SHA256SUMS")
        if missing:
            raise ValueError(
                "Built zip missing required entries:\n  - " + "\n  - ".join(missing)
            )

        # 2. Check no forbidden paths / no vdlu / no CRLF in text files
        for name in names:
            if name.endswith("/"):
                continue
            if is_forbidden_relpath(name):
                raise ValueError(f"Forbidden entry inside zip: {name}")
            if is_text_relpath(name):
                raw = zf.read(name)
                if b"\r\n" in raw or b"\r" in raw:
                    raise ValueError(f"Non-LF line ending inside zip entry: {name}")

        # 3. Verify SHA256SUMS completeness & cryptographic match
        manifest_text = zf.read("SHA256SUMS").decode("utf-8")
        manifest_map: dict[str, str] = {}
        for lineno, line in enumerate(manifest_text.splitlines(), start=1):
            if not line or line.startswith("#"):
                continue
            if "  " not in line:
                raise ValueError(f"Malformed SHA256SUMS line {lineno}: {line!r}")
            exp_hash, rel = line.split("  ", 1)
            if len(exp_hash) != 64 or any(c not in "0123456789abcdef" for c in exp_hash):
                raise ValueError(f"Invalid SHA-256 hex on line {lineno}: {exp_hash!r}")
            if rel.startswith("META-INF/") or rel == "SHA256SUMS":
                raise ValueError(f"Unexpected entry in SHA256SUMS: {rel}")
            manifest_map[rel] = exp_hash

        expected_hashed = {
            n
            for n in names
            if not n.endswith("/") and not n.startswith("META-INF/") and n != "SHA256SUMS"
        }
        if set(manifest_map.keys()) != expected_hashed:
            missing_m = sorted(expected_hashed - set(manifest_map.keys()))
            extra_m = sorted(set(manifest_map.keys()) - expected_hashed)
            raise ValueError(
                f"SHA256SUMS coverage mismatch (missing={missing_m}, extra={extra_m})"
            )

        for rel, exp_hash in manifest_map.items():
            got_hash = sha256_bytes(zf.read(rel))
            if got_hash != exp_hash:
                raise ValueError(
                    f"SHA256SUMS digest mismatch for {rel}: expected {exp_hash}, got {got_hash}"
                )

    zip_digest = sha256_file(zip_path)
    if sidecar_path is not None:
        if not sidecar_path.is_file():
            raise FileNotFoundError(f"Missing sidecar checksum file: {sidecar_path}")
        sidecar_line = sidecar_path.read_text(encoding="utf-8").strip()
        expected_line = f"{zip_digest}  {zip_path.name}"
        if sidecar_line != expected_line:
            raise ValueError(
                f"Sidecar .sha256 mismatch: expected {expected_line!r}, got {sidecar_line!r}"
            )

    return {
        "zip_path": str(zip_path),
        "zip_bytes": zip_path.stat().st_size,
        "zip_sha256": zip_digest,
        "total_entries": len(names),
        "verified_manifest_entries": len(manifest_map),
    }


def package_module(repo_root: Path, output_path: Path | None = None) -> dict[str, int | str]:
    props = parse_module_prop(repo_root / "module.prop")
    version = props["version"]
    if output_path is None:
        output_path = repo_root / "dist" / f"VD-KeyVault-{version}-arm64-v8a.zip"

    entries = collect_module_files(repo_root)
    validate_collected_files(entries)
    manifest_bytes = build_sha256sums_manifest(entries)

    output_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_zip = output_path.with_suffix(output_path.suffix + ".tmp")
    try:
        with zipfile.ZipFile(tmp_zip, "w") as zf:
            for rel_posix, fpath in entries:
                write_zip_entry(
                    zf,
                    rel_posix,
                    fpath.read_bytes(),
                    executable=is_executable_relpath(rel_posix),
                )
            write_zip_entry(zf, "SHA256SUMS", manifest_bytes, executable=False)
        tmp_zip.replace(output_path)
    finally:
        if tmp_zip.exists():
            tmp_zip.unlink()

    zip_digest = sha256_file(output_path)
    sidecar_path = Path(str(output_path) + ".sha256")
    sidecar_path.write_text(f"{zip_digest}  {output_path.name}\n", encoding="utf-8", newline="\n")

    return verify_zip(output_path, sidecar_path)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Package and verify the VD-KeyVault flashable KernelSU/APatch/Magisk module."
    )
    parser.add_argument(
        "--repo",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Path to the vd-keyvault repository root",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=None,
        help="Output zip path (default: dist/VD-KeyVault-<version>-arm64-v8a.zip)",
    )
    parser.add_argument(
        "--verify-only",
        action="store_true",
        help="Verify an existing zip and its .sha256 sidecar without rebuilding",
    )
    parser.add_argument("--quiet", action="store_true", help="Suppress summary output")
    args = parser.parse_args(argv)

    repo_root = args.repo.resolve()
    try:
        if args.verify_only:
            props = parse_module_prop(repo_root / "module.prop")
            zpath = (
                args.output.resolve()
                if args.output
                else repo_root / "dist" / f"VD-KeyVault-{props['version']}-arm64-v8a.zip"
            )
            sc = Path(str(zpath) + ".sha256")
            info = verify_zip(zpath, sc if sc.is_file() else None)
        else:
            out = args.output.resolve() if args.output else None
            info = package_module(repo_root, out)

        if not args.quiet:
            print(f"[OK] Packaged & verified: {info['zip_path']}")
            print(f"     Size              : {info['zip_bytes']:,} bytes")
            print(f"     SHA-256           : {info['zip_sha256']}")
            print(f"     Archive entries   : {info['total_entries']}")
            print(f"     SHA256SUMS entries: {info['verified_manifest_entries']}")
        return 0
    except Exception as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
