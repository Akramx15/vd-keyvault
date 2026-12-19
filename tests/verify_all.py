#!/usr/bin/env python3
"""
VD-KeyVault :: Independent End-to-End Verification Suite (tests/verify_all.py)

Performs:
  1. Static & Syntax Audit:
     - LF-only line endings across all scripts, configs, WebUI, i18n, and docs
     - POSIX shell syntax (`sh -n`) + safety lint (zero `ARGIND`, zero `pidof`,
       zero global `export LD_LIBRARY_PATH`, zero active `vdlu` auto-updater)
     - JS syntax (`node --check`) on `webroot/*.js` and inline `docs/index.html` scripts
     - i18n JSON validity, 100% key parity, and `{placeholder}` parity (`en.json` <-> `ar.json`)
     - Full `webroot/api.js` -> `common/vdkv-ctl.sh` -> engine dispatch parity
     - Binary provenance SHA-256 verification (23 ELF64 AArch64 binaries/libs)
       and `extras/PortableKeystore.apk` structural check
  2. Automated Test Suite & Packaging Verification:
     - Runs `tests/test_backup_engine.py` and `tests/test_keyvault_engine.py`
     - Builds and cryptographically verifies flashable zip via `scripts/package_module.py`
       including CRC, required files, zero forbidden/vdlu entries, LF-only text entries,
       UNIX executable modes, internal `SHA256SUMS` coverage, and sidecar `.sha256`
  3. Safe Read-Only Live Check on Real Android 17 Device (`ssh phone`):
     - Strictly READ-ONLY inside isolated `/data/local/tmp/vdkv_verify/`
     - Never touches live `/sdcard/Download/Hf`, `/data/misc/keystore/omk`, or `/data/adb/modules`
     - Verifies real Android 17 `mksh -n`, `omk-status`, `omk-inspect app.baly.passenger`,
       `browse-dir /sdcard/Download`, `scan-backups /sdcard/Download/Hf`, `list-apps`,
       and `self-test`
     - Cleans up `/data/local/tmp/vdkv_verify/` unconditionally in `finally:`

Usage:
  python tests/verify_all.py                 # Full verification (static + unit + package + live phone)
  python tests/verify_all.py --skip-device   # Offline/CI verification (skips ssh phone live check)
  python tests/verify_all.py --skip-unit     # Skip slow unittest modules (static + package + device)
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile
from pathlib import Path
from typing import Any


TEXT_EXTS = {
    ".sh", ".prop", ".rule", ".js", ".css", ".html", ".json", ".svg",
    ".txt", ".md", ".yml", ".yaml", ".py", ".gitattributes", ".gitignore",
}
TEXT_NAMES = {
    "LICENSE", "NOTICE", "update-binary", "updater-script",
    "SHA256SUMS", ".gitignore", ".gitattributes",
}
REQUIRED_ARM64_BINS = (
    "tar", "zstd", "gzip", "sqlite3", "jq", "abx2xml", "xml2abx", "openssl",
)
REQUIRED_COMMON_SCRIPTS = (
    "vdkv-ctl.sh",
    "vdkv-jobs.sh",
    "vdkv-storage.sh",
    "vdkv-backup.sh",
    "vdkv-omk.sh",
    "vdkv-keyvault.sh",
)


class Verifier:
    def __init__(self, repo: Path) -> None:
        self.repo = repo.resolve()
        self.results: list[tuple[str, bool, str]] = []

    def record(self, name: str, ok: bool, detail: str) -> bool:
        self.results.append((name, ok, detail))
        tag = "PASS" if ok else "FAIL"
        print(f"[{tag}] {name}: {detail}")
        return ok

    @staticmethod
    def sha256_file(path: Path) -> str:
        h = hashlib.sha256()
        with path.open("rb") as fh:
            for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                h.update(chunk)
        return h.hexdigest()

    @staticmethod
    def find_posix_shell() -> str | None:
        candidates = [
            shutil.which("sh"),
            r"C:\Program Files\Git\bin\sh.exe",
            r"C:\Program Files\Git\usr\bin\sh.exe",
            shutil.which("bash"),
        ]
        for c in candidates:
            if c and Path(c).is_file():
                try:
                    p = subprocess.run([c, "-c", "echo ok"], capture_output=True, text=True, timeout=5)
                    if p.returncode == 0 and "ok" in p.stdout:
                        return c
                except Exception:
                    pass
        return None

    # ------------------------------------------------------------------
    # 1. Static & Syntax Audit
    # ------------------------------------------------------------------
    def check_lf_line_endings(self) -> None:
        bad: list[str] = []
        checked = 0
        for root, dirs, files in os.walk(self.repo):
            dirs[:] = [d for d in dirs if d not in {".git", "__pycache__", "dist", "node_modules"}]
            for fn in files:
                fp = Path(root) / fn
                rel = fp.relative_to(self.repo).as_posix()
                if fp.suffix.lower() in TEXT_EXTS or fp.name in TEXT_NAMES:
                    checked += 1
                    raw = fp.read_bytes()
                    if b"\r\n" in raw or b"\r" in raw:
                        bad.append(rel)
        if bad:
            self.record("static.lf_line_endings", False, f"CRLF/CR found in: {', '.join(sorted(bad))}")
        else:
            self.record("static.lf_line_endings", True, f"All {checked} text/script files are LF-only")

    def check_no_vdlu_updater(self) -> None:
        bad_files: list[str] = []
        bad_refs: list[str] = []
        for root, dirs, files in os.walk(self.repo):
            dirs[:] = [d for d in dirs if d not in {".git", "__pycache__", "dist", "node_modules"}]
            for fn in files:
                fp = Path(root) / fn
                rel = fp.relative_to(self.repo).as_posix()
                if "vdlu" in rel.lower():
                    bad_files.append(rel)
                if rel.startswith(("common/", "webroot/", "service.sh", "uninstall.sh")):
                    if fp.suffix.lower() in {".sh", ".js", ".html", ".css", ".json"}:
                        txt = fp.read_text(encoding="utf-8", errors="replace")
                        for idx, line in enumerate(txt.splitlines(), start=1):
                            if "vdlu" in line.lower() and not line.lstrip().startswith(("#", "//", "/*")):
                                bad_refs.append(f"{rel}:{idx}")
        if bad_files or bad_refs:
            self.record(
                "static.no_vdlu_updater",
                False,
                f"files={bad_files} refs={bad_refs}",
            )
        else:
            self.record("static.no_vdlu_updater", True, "Zero upstream VDLU updater files or runtime hooks")

    def check_shell_syntax_and_lint(self) -> None:
        sh_files = sorted(
            [
                self.repo / "customize.sh",
                self.repo / "service.sh",
                self.repo / "uninstall.sh",
                self.repo / "META-INF/com/google/android/update-binary",
            ]
            + list((self.repo / "common").glob("*.sh"))
        )
        missing = [p.relative_to(self.repo).as_posix() for p in sh_files if not p.is_file()]
        if missing:
            self.record("static.shell_syntax", False, f"Missing shell files: {missing}")
            return

        shell = self.find_posix_shell()
        syntax_errors: list[str] = []
        lint_issues: list[str] = []

        for fp in sh_files:
            rel = fp.relative_to(self.repo).as_posix()
            if shell:
                p = subprocess.run([shell, "-n", str(fp)], capture_output=True, text=True)
                if p.returncode != 0:
                    syntax_errors.append(f"{rel}: {(p.stderr or p.stdout).strip()}")

            lines = fp.read_text(encoding="utf-8").splitlines()
            for lineno, line in enumerate(lines, start=1):
                stripped = line.lstrip()
                if stripped.startswith("#"):
                    continue
                if re.search(r"\bARGIND\b", line):
                    lint_issues.append(f"{rel}:{lineno}: uses gawk-only ARGIND")
                if re.search(r"(^|[;&|`(\s])pidof\s", line):
                    lint_issues.append(f"{rel}:{lineno}: invokes pidof (D-state hang risk on Android 15-17)")
                if re.search(r"^\s*export\s+LD_LIBRARY_PATH\b", line):
                    lint_issues.append(f"{rel}:{lineno}: globally exports LD_LIBRARY_PATH (breaks Android app_process)")
                if re.search(r"\binstall-multiple\b", line):
                    lint_issues.append(f"{rel}:{lineno}: uses pm install-multiple (fails on Android 17)")
                if re.search(r"(^|[;&|\s])eval\s", line):
                    lint_issues.append(f"{rel}:{lineno}: uses eval (command injection risk)")

        if syntax_errors or lint_issues:
            self.record(
                "static.shell_syntax_and_lint",
                False,
                "; ".join(syntax_errors + lint_issues),
            )
        else:
            self.record(
                "static.shell_syntax_and_lint",
                True,
                f"All {len(sh_files)} shell scripts passed syntax ({shell or 'skipped'}) & Android 17 safety lint",
            )

    def check_js_and_i18n(self) -> None:
        node = shutil.which("node")
        if not node:
            self.record("static.js_syntax", False, "node binary not found in PATH")
        else:
            js_files = sorted((self.repo / "webroot").glob("*.js"))
            errs: list[str] = []
            for fp in js_files:
                p = subprocess.run([node, "--check", str(fp)], capture_output=True, text=True)
                if p.returncode != 0:
                    errs.append(f"{fp.name}: {(p.stderr or p.stdout).strip()}")
            # Also check inline <script> blocks in docs/index.html
            docs_html = self.repo / "docs/index.html"
            if docs_html.is_file():
                html_txt = docs_html.read_text(encoding="utf-8")
                scripts = re.findall(r"<script(?:\s[^>]*)?>(.*?)</script>", html_txt, flags=re.S | re.I)
                for idx, sc in enumerate(scripts, start=1):
                    if not sc.strip():
                        continue
                    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=False) as tf:
                        tf.write(sc)
                        tpath = Path(tf.name)
                    try:
                        p = subprocess.run([node, "--check", str(tpath)], capture_output=True, text=True)
                        if p.returncode != 0:
                            errs.append(f"docs/index.html<script#{idx}>: {(p.stderr or p.stdout).strip()}")
                    finally:
                        tpath.unlink(missing_ok=True)
            if errs:
                self.record("static.js_syntax", False, "; ".join(errs))
            else:
                self.record("static.js_syntax", True, f"node --check passed on {len(js_files)} webroot JS files + docs/index.html")

        en_path = self.repo / "webroot/i18n/en.json"
        ar_path = self.repo / "webroot/i18n/ar.json"
        try:
            en = json.loads(en_path.read_text(encoding="utf-8"))
            ar = json.loads(ar_path.read_text(encoding="utf-8"))
        except Exception as exc:
            self.record("static.i18n_parity", False, f"Invalid JSON: {exc}")
            return

        en_keys = set(en.keys())
        ar_keys = set(ar.keys())
        only_en = sorted(en_keys - ar_keys)
        only_ar = sorted(ar_keys - en_keys)
        ph_mismatches: list[str] = []
        for k in sorted(en_keys & ar_keys):
            p_en = set(re.findall(r"\{[a-zA-Z0-9_]+\}", str(en[k])))
            p_ar = set(re.findall(r"\{[a-zA-Z0-9_]+\}", str(ar[k])))
            if p_en != p_ar:
                ph_mismatches.append(f"{k} (en={sorted(p_en)} vs ar={sorted(p_ar)})")

        if only_en or only_ar or ph_mismatches:
            self.record(
                "static.i18n_parity",
                False,
                f"only_en={only_en}, only_ar={only_ar}, placeholder_mismatch={ph_mismatches}",
            )
        else:
            self.record(
                "static.i18n_parity",
                True,
                f"en.json & ar.json valid with {len(en_keys)} identical keys & matching placeholders",
            )

        # Verify WebUI DOM IDs, i18n key usage, and zero external URLs
        html_txt = (self.repo / "webroot/index.html").read_text(encoding="utf-8")
        app_txt = (self.repo / "webroot/app.js").read_text(encoding="utf-8")
        html_ids = set(re.findall(r'id="([^"]+)"', html_txt))
        dyn_ids = set(re.findall(r'id="([^"]+)"', app_txt))
        used_ids = sorted(set(re.findall(r"\$\('([^']+)'\)", app_txt)))
        missing_ids = [i for i in used_ids if i not in html_ids and i not in dyn_ids]

        html_keys = set(re.findall(r'data-i18n(?:-[a-z]+)?="([^"]+)"', html_txt))
        js_keys = set(re.findall(r"\bt\('([^']+)'", app_txt))
        missing_keys = sorted((html_keys | js_keys) - en_keys)

        ext_urls: list[str] = []
        for fp in sorted((self.repo / "webroot").rglob("*")):
            if fp.is_file() and fp.suffix.lower() in {".html", ".css", ".js"}:
                found = re.findall(r'https?://[^\s"\'<>)]+', fp.read_text(encoding="utf-8"))
                if found:
                    ext_urls.append(f"{fp.name}:{found[0]}")

        if missing_ids or missing_keys or ext_urls:
            self.record(
                "static.webui_integrity",
                False,
                f"missing_ids={missing_ids} missing_i18n={missing_keys} ext_urls={ext_urls}",
            )
        else:
            self.record(
                "static.webui_integrity",
                True,
                f"{len(used_ids)} DOM IDs & {len(html_keys | js_keys)} i18n refs verified; 100% offline",
            )

    def check_api_ctl_dispatch_parity(self) -> None:
        api_js = (self.repo / "webroot/api.js").read_text(encoding="utf-8")
        ctl_sh = (self.repo / "common/vdkv-ctl.sh").read_text(encoding="utf-8")

        api_actions = sorted(set(re.findall(r"execCtl\(\s*'([^']+)'", api_js)))
        if not api_actions:
            self.record("static.api_ctl_parity", False, "No execCtl() calls found in webroot/api.js")
            return

        # Extract case branch tokens from vdkv-ctl.sh main router
        router_idx = ctl_sh.find('case "$_action" in')
        if router_idx == -1:
            self.record("static.api_ctl_parity", False, "Could not locate main case router in common/vdkv-ctl.sh")
            return
        router_block = ctl_sh[router_idx:]
        dispatched: set[str] = set()
        for m in re.finditer(r"^\s*([a-zA-Z0-9_|-]+)\)", router_block, flags=re.M):
            for tok in m.group(1).split("|"):
                dispatched.add(tok.strip())

        missing_in_ctl = [a for a in api_actions if a not in dispatched]

        # Also verify every target subcommand called by vdkv-ctl.sh exists in its engine script
        engine_mismatches: list[str] = []
        engine_texts = {
            name: (self.repo / "common" / name).read_text(encoding="utf-8")
            for name in REQUIRED_COMMON_SCRIPTS
            if (self.repo / "common" / name).is_file()
        }
        # Match sh "$_sc" <subcmd> or ctl_dispatch_payload_cmd "<script>" "<subcmd>"
        for m in re.finditer(r'ctl_dispatch_payload_cmd\s+"([^"]+)"\s+"([^"]+)"', router_block):
            sc_name, subcmd = m.group(1), m.group(2)
            txt = engine_texts.get(sc_name, "")
            if not re.search(rf"(^|\|)\s*{re.escape(subcmd)}(\||\))", txt, flags=re.M):
                engine_mismatches.append(f"{sc_name} missing {subcmd}")

        # Match block-level script -> subcmd pairs
        for block in router_block.split(";;"):
            ms = re.search(r'ctl_require_script\s+"([^"]+)"', block)
            mc = re.search(r'sh\s+"\$_sc"\s+([a-zA-Z0-9_-]+)', block)
            if ms and mc:
                sc_name, subcmd = ms.group(1), mc.group(1)
                txt = engine_texts.get(sc_name, "")
                if not re.search(rf"(^|\|)\s*{re.escape(subcmd)}(\||\))", txt, flags=re.M):
                    engine_mismatches.append(f"{sc_name} missing {subcmd}")

        if missing_in_ctl or engine_mismatches:
            self.record(
                "static.api_ctl_parity",
                False,
                f"missing_in_ctl={missing_in_ctl}; engine_mismatches={engine_mismatches}",
            )
        else:
            self.record(
                "static.api_ctl_parity",
                True,
                f"All {len(api_actions)} webroot/api.js actions dispatched by vdkv-ctl.sh & matched in target engines",
            )

    def check_binaries_provenance_and_apk(self) -> None:
        prov_path = self.repo / "bin/arm64-v8a/PROVENANCE.json"
        if not prov_path.is_file():
            self.record("static.binaries_and_apk", False, "Missing bin/arm64-v8a/PROVENANCE.json")
            return
        prov = json.loads(prov_path.read_text(encoding="utf-8"))
        entries = prov.get("files") or prov.get("binaries") or []
        issues: list[str] = []

        for b in REQUIRED_ARM64_BINS:
            bp = self.repo / "bin/arm64-v8a" / b
            if not bp.is_file():
                issues.append(f"missing bin/arm64-v8a/{b}")
            else:
                hdr = bp.read_bytes()[:20]
                # ELF magic + ELFCLASS64 (2) + EM_AARCH64 (183 = 0xb7 LE)
                if hdr[:5] != b"\x7fELF\x02" or int.from_bytes(hdr[18:20], "little") != 183:
                    issues.append(f"not ELF64 AArch64: bin/arm64-v8a/{b}")

        verified_prov = 0
        if isinstance(entries, list):
            for ent in entries:
                rel = ent.get("relpath") or ent.get("path") or ""
                exp = ent.get("sha256") or ""
                if not rel or not exp:
                    continue
                fp = self.repo / rel if (self.repo / rel).is_file() else self.repo / "bin/arm64-v8a" / rel
                if not fp.is_file():
                    issues.append(f"provenance file missing: {rel}")
                else:
                    got = self.sha256_file(fp)
                    if got != exp:
                        issues.append(f"SHA-256 mismatch on {rel}")
                    else:
                        verified_prov += 1

        apk_path = self.repo / "extras/PortableKeystore.apk"
        if not apk_path.is_file():
            issues.append("missing extras/PortableKeystore.apk")
        else:
            try:
                with zipfile.ZipFile(apk_path, "r") as zf:
                    names = set(zf.namelist())
                    if "AndroidManifest.xml" not in names or not any(n.endswith(".dex") for n in names):
                        issues.append("PortableKeystore.apk missing AndroidManifest.xml or .dex")
            except Exception as exc:
                issues.append(f"PortableKeystore.apk invalid zip: {exc}")

        if issues:
            self.record("static.binaries_and_apk", False, "; ".join(issues))
        else:
            self.record(
                "static.binaries_and_apk",
                True,
                f"8/8 ELF64 AArch64 binaries + {verified_prov} provenance digests + PortableKeystore.apk valid",
            )

    # ------------------------------------------------------------------
    # 2. Automated Unit Tests & Flashable Module Packaging
    # ------------------------------------------------------------------
    def run_unit_tests(self) -> None:
        for mod in ("tests.test_backup_engine", "tests.test_keyvault_engine"):
            t0 = time.monotonic()
            p = subprocess.run(
                [sys.executable, "-m", "unittest", "-v", mod],
                cwd=str(self.repo),
                capture_output=True,
                text=True,
            )
            dt = time.monotonic() - t0
            out = (p.stderr or "") + "\n" + (p.stdout or "")
            m = re.search(r"Ran (\d+) tests? in", out)
            cnt = m.group(1) if m else "?"
            if p.returncode == 0:
                self.record(f"unit.{mod.split('.')[-1]}", True, f"{cnt} tests OK in {dt:.1f}s")
            else:
                tail = "\n".join(out.strip().splitlines()[-15:])
                self.record(f"unit.{mod.split('.')[-1]}", False, f"Failed ({dt:.1f}s):\n{tail}")

    def check_packaging_e2e(self) -> None:
        pkg_script = self.repo / "scripts/package_module.py"
        if not pkg_script.is_file():
            self.record("package.e2e", False, "Missing scripts/package_module.py")
            return

        with tempfile.TemporaryDirectory(prefix="vdkv_pkg_verify_") as td:
            out_zip = Path(td) / "VD-KeyVault-verify-arm64-v8a.zip"
            p = subprocess.run(
                [sys.executable, str(pkg_script), "--repo", str(self.repo), "--output", str(out_zip)],
                cwd=str(self.repo),
                capture_output=True,
                text=True,
            )
            if p.returncode != 0:
                self.record("package.e2e", False, f"package_module.py failed: {(p.stderr or p.stdout).strip()}")
                return

            sidecar = Path(str(out_zip) + ".sha256")
            if not out_zip.is_file() or not sidecar.is_file():
                self.record("package.e2e", False, "Zip or .sha256 sidecar not produced")
                return

            issues: list[str] = []
            zip_sha = self.sha256_file(out_zip)
            sc_text = sidecar.read_text(encoding="utf-8").strip()
            if sc_text != f"{zip_sha}  {out_zip.name}":
                issues.append(f"Sidecar mismatch: {sc_text!r}")

            with zipfile.ZipFile(out_zip, "r") as zf:
                bad_crc = zf.testzip()
                if bad_crc is not None:
                    issues.append(f"Corrupt CRC: {bad_crc}")
                names = set(zf.namelist())
                required = [
                    "module.prop", "customize.sh", "service.sh", "uninstall.sh", "sepolicy.rule",
                    "LICENSE", "NOTICE", "SHA256SUMS", "extras/PortableKeystore.apk",
                    "META-INF/com/google/android/update-binary",
                    "META-INF/com/google/android/updater-script",
                ] + [f"common/{s}" for s in REQUIRED_COMMON_SCRIPTS] + [
                    f"bin/arm64-v8a/{b}" for b in REQUIRED_ARM64_BINS
                ]
                for r in required:
                    if r not in names:
                        issues.append(f"Missing in zip: {r}")

                for info in zf.infolist():
                    n = info.filename
                    if "vdlu" in n.lower():
                        issues.append(f"Forbidden vdlu entry in zip: {n}")
                    if n.startswith(("tests/", "docs/", ".git/", ".github/", "scripts/")):
                        issues.append(f"Forbidden repo-only entry in zip: {n}")
                    if n.endswith(".sh") or n == "META-INF/com/google/android/update-binary":
                        mode = (info.external_attr >> 16) & 0o777
                        if (mode & 0o111) == 0:
                            issues.append(f"Non-executable mode {oct(mode)} on {n}")
                    if Path(n).suffix.lower() in TEXT_EXTS or Path(n).name in TEXT_NAMES:
                        raw = zf.read(n)
                        if b"\r\n" in raw or b"\r" in raw:
                            issues.append(f"Non-LF line ending inside zip: {n}")

                # Verify SHA256SUMS entries match customize.sh parsing rules
                sums = zf.read("SHA256SUMS").decode("utf-8").splitlines()
                sum_map: dict[str, str] = {}
                for line in sums:
                    if not line or line.startswith("#"):
                        continue
                    exp_h, rel = line.split("  ", 1)
                    if ".." in rel or rel.startswith("/"):
                        issues.append(f"Unsafe path in SHA256SUMS: {rel}")
                    sum_map[rel] = exp_h
                    if rel not in names:
                        issues.append(f"SHA256SUMS references missing file: {rel}")
                    else:
                        got_h = hashlib.sha256(zf.read(rel)).hexdigest()
                        if got_h != exp_h:
                            issues.append(f"SHA256SUMS mismatch for {rel}")

                expected_non_meta = {
                    n for n in names
                    if not n.endswith("/") and not n.startswith("META-INF/") and n != "SHA256SUMS"
                }
                if set(sum_map.keys()) != expected_non_meta:
                    issues.append("SHA256SUMS does not cover 100% of non-META-INF files")

            if issues:
                self.record("package.e2e", False, "; ".join(issues[:8]))
            else:
                self.record(
                    "package.e2e",
                    True,
                    f"Built & verified flashable zip ({out_zip.stat().st_size:,} bytes, {len(names)} entries, {len(sum_map)} SHA256SUMS verified)",
                )

    # ------------------------------------------------------------------
    # 3. Safe Read-Only Live Check on Real Android 17 Device (ssh phone)
    # ------------------------------------------------------------------
    def check_live_android17_readonly(self) -> None:
        ssh = shutil.which("ssh")
        if not ssh:
            self.record("device.ssh_available", False, "ssh binary not found in PATH")
            return

        # Quick connectivity probe
        probe = subprocess.run(
            [ssh, "-o", "ConnectTimeout=6", "-o", "BatchMode=yes", "phone",
             "printf '%s|%s|%s\\n' \"$(id -u)\" \"$(getprop ro.build.version.sdk)\" \"$(uname -m)\""],
            capture_output=True, text=True, timeout=12,
        )
        if probe.returncode != 0:
            self.record("device.connect", False, f"ssh phone failed: {(probe.stderr or probe.stdout).strip()}")
            return

        parts = probe.stdout.strip().split("|")
        self.record("device.connect", True, f"Connected via VD Dropbear SSH (uid={parts[0]}, SDK={parts[1]}, arch={parts[2]})")

        # Pack ONLY runtime scripts + arm64 binaries into in-memory tar.gz
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz", format=tarfile.USTAR_FORMAT) as tf:
            for item in ("module.prop", "customize.sh", "service.sh", "uninstall.sh", "common", "bin"):
                p = self.repo / item
                if p.is_file():
                    tf.add(p, arcname=item)
                elif p.is_dir():
                    for root, _, files in os.walk(p):
                        for fn in files:
                            fp = Path(root) / fn
                            tf.add(fp, arcname=fp.relative_to(self.repo).as_posix())

        remote_dir = "/data/local/tmp/vdkv_verify"
        try:
            up = subprocess.run(
                [ssh, "-o", "ConnectTimeout=8", "-o", "BatchMode=yes", "phone",
                 f"rm -rf {remote_dir} && mkdir -p {remote_dir}/state {remote_dir}/tmp && tar -xzf - -C {remote_dir}"],
                input=buf.getvalue(), capture_output=True, timeout=30,
            )
            if up.returncode != 0:
                self.record("device.upload_tmp", False, (up.stderr or up.stdout).decode(errors="replace").strip())
                return

            # Ensure executable bits inside /data/local/tmp/vdkv_verify ONLY
            chmod_cmd = (
                f"chmod 0755 {remote_dir}/*.sh {remote_dir}/common/*.sh "
                f"{remote_dir}/bin/arm64-v8a/tar {remote_dir}/bin/arm64-v8a/zstd "
                f"{remote_dir}/bin/arm64-v8a/gzip {remote_dir}/bin/arm64-v8a/sqlite3 "
                f"{remote_dir}/bin/arm64-v8a/jq {remote_dir}/bin/arm64-v8a/abx2xml "
                f"{remote_dir}/bin/arm64-v8a/xml2abx {remote_dir}/bin/arm64-v8a/openssl "
                f"{remote_dir}/bin/arm64-v8a/lib/*.so*"
            )
            subprocess.run([ssh, "-o", "BatchMode=yes", "phone", chmod_cmd], check=True, capture_output=True, timeout=15)

            def run_remote(cmd: str, timeout: int = 30) -> tuple[int, str, str]:
                env_prefix = (
                    f"export VDKV_MODDIR={remote_dir} "
                    f"VDKV_STATE_DIR={remote_dir}/state "
                    f"VDKV_TMP_DIR={remote_dir}/tmp; "
                )
                r = subprocess.run(
                    [ssh, "-o", "BatchMode=yes", "phone", "/system/bin/sh -s"],
                    input=(env_prefix + cmd + "\n").encode("utf-8"),
                    capture_output=True, timeout=timeout,
                )
                return r.returncode, r.stdout.decode("utf-8", errors="replace"), r.stderr.decode("utf-8", errors="replace")

            # 3.1 mksh -n on EVERY script on real Android 17
            rc, out, err = run_remote(
                f'fail=0; for s in {remote_dir}/*.sh {remote_dir}/common/*.sh; do '
                '/system/bin/sh -n "$s" || { echo "FAIL:$s"; fail=1; }; done; exit $fail'
            )
            self.record("device.mksh_syntax", rc == 0, "All 9 scripts passed real Android 17 mksh -n" if rc == 0 else (out + err).strip())

            ctl = f"/system/bin/sh {remote_dir}/common/vdkv-ctl.sh"

            # 3.2 omk-status
            rc, out, err = run_remote(f"{ctl} omk-status")
            try:
                data = json.loads(out.strip())
                issues = []
                if not data.get("ok"):
                    issues.append("ok!=true")
                if not data.get("omk_installed"):
                    issues.append("omk_installed!=true")
                if not data.get("omk_version"):
                    issues.append("omk_version is empty (check /data/adb/modules/oh_my_keymint vs ohmykeymint!)")
                if not data.get("keymint_daemon_running"):
                    issues.append("keymint_daemon_running!=true")
                if not data.get("injector_daemon_running"):
                    issues.append("injector_daemon_running!=true")
                if not data.get("keystore2_injected"):
                    issues.append("keystore2_injected!=true")
                cc = data.get("crash_count")
                if not isinstance(cc, int) or cc < 0 or cc > 1000:
                    issues.append(f"invalid crash_count={cc!r} (crash_count file has boot_id UUID on line 1!)")
                if not data.get("gms_shield_safe"):
                    issues.append(f"gms_shield_safe!=true violations={data.get('gms_shield_violations')}")
                if not data.get("vector_module_enabled"):
                    issues.append("vector_module_enabled!=true")
                if "app.baly.passenger" not in (data.get("scoop") or []):
                    issues.append("app.baly.passenger missing from scoop")
                if "app.baly.passenger" not in (data.get("vector_scope") or []):
                    issues.append("app.baly.passenger missing from vector_scope")
                if issues:
                    self.record("device.omk_status", False, "; ".join(issues))
                else:
                    self.record(
                        "device.omk_status",
                        True,
                        f"omk={data['omk_version']}, injected=true, crashes={cc}, scoop={data['scoop']}, vector_scope={data['vector_scope']}, gms_shield=safe",
                    )
            except Exception as exc:
                self.record("device.omk_status", False, f"Invalid JSON (rc={rc}): {exc} | raw={out[:300]!r} err={err[:200]!r}")

            # 3.3 omk-inspect app.baly.passenger
            rc, out, err = run_remote(f"{ctl} omk-inspect app.baly.passenger")
            try:
                data = json.loads(out.strip())
                issues = []
                if not data.get("ok"):
                    issues.append("ok!=true")
                if not data.get("installed") or not isinstance(data.get("uid"), int):
                    issues.append(f"installed/uid bad: {data.get('installed')}/{data.get('uid')}")
                if not data.get("in_omk") or not data.get("in_vector_scope"):
                    issues.append(f"in_omk={data.get('in_omk')} in_vector_scope={data.get('in_vector_scope')}")
                if (data.get("omk_key_count") or 0) < 1:
                    issues.append(f"omk_key_count={data.get('omk_key_count')}")
                if not data.get("ssaid"):
                    issues.append("ssaid missing/empty (abx2xml check)")
                if data.get("readiness") not in {"ready", "needs_regen"}:
                    issues.append(f"unexpected readiness={data.get('readiness')!r}")
                if not data.get("advice_en") or not data.get("advice_ar"):
                    issues.append("missing bilingual advice_en/advice_ar")
                if issues:
                    self.record("device.omk_inspect", False, "; ".join(issues))
                else:
                    self.record(
                        "device.omk_inspect",
                        True,
                        f"uid={data['uid']}, omk_keys={data['omk_key_count']}, hw_keys={data['hw_key_count']}, accounts={data['account_count']}, ssaid={data['ssaid']}, readiness={data['readiness']}",
                    )
            except Exception as exc:
                self.record("device.omk_inspect", False, f"Invalid JSON (rc={rc}): {exc} | raw={out[:300]!r}")

            # 3.4 browse-dir /sdcard/Download
            rc, out, err = run_remote(f"{ctl} browse-dir /sdcard/Download")
            try:
                data = json.loads(out.strip())
                issues = []
                if not data.get("ok") or data.get("path") != "/sdcard/Download":
                    issues.append(f"bad ok/path: {data.get('ok')}/{data.get('path')}")
                if not data.get("writable"):
                    issues.append("writable!=true")
                fb = data.get("free_bytes", 0)
                if not isinstance(fb, int) or fb <= 0:
                    issues.append(f"invalid free_bytes={fb}")
                subdirs = {d["name"]: d for d in (data.get("subdirectories") or [])}
                if "Hf" not in subdirs:
                    issues.append("Hf folder not listed in /sdcard/Download")
                elif subdirs["Hf"].get("detected_format") not in {"neobackup", "mixed"}:
                    issues.append(f"Hf detected_format={subdirs['Hf'].get('detected_format')!r} (expected neobackup)")
                if issues:
                    self.record("device.browse_dir", False, "; ".join(issues))
                else:
                    self.record(
                        "device.browse_dir",
                        True,
                        f"path=/sdcard/Download, free={fb / (1024**3):.1f} GiB, subdirs={len(subdirs)}, Hf={subdirs['Hf']['detected_format']}",
                    )
            except Exception as exc:
                self.record("device.browse_dir", False, f"Invalid JSON (rc={rc}): {exc} | raw={out[:300]!r}")

            # 3.5 scan-backups /sdcard/Download/Hf
            t0 = time.monotonic()
            rc, out, err = run_remote(f"{ctl} scan-backups /sdcard/Download/Hf", timeout=30)
            dt = time.monotonic() - t0
            try:
                data = json.loads(out.strip())
                issues = []
                if not data.get("ok"):
                    issues.append("ok!=true")
                if data.get("detected_format") not in {"neobackup", "mixed"}:
                    issues.append(f"detected_format={data.get('detected_format')!r}")
                if (data.get("app_count") or 0) <= 0 or (data.get("snapshot_count") or 0) <= 0:
                    issues.append(f"app_count={data.get('app_count')} snapshot_count={data.get('snapshot_count')}")
                if issues:
                    self.record("device.scan_backups_hf", False, "; ".join(issues))
                else:
                    self.record(
                        "device.scan_backups_hf",
                        True,
                        f"format={data['detected_format']}, apps={data['app_count']}, snapshots={data['snapshot_count']} in {dt:.2f}s",
                    )
            except Exception as exc:
                self.record("device.scan_backups_hf", False, f"Invalid JSON (rc={rc}): {exc} | raw={out[:300]!r}")

            # 3.6 list-apps (user & omk)
            t0 = time.monotonic()
            rc, out, err = run_remote(f"{ctl} list-apps --filter user", timeout=30)
            dt = time.monotonic() - t0
            try:
                data = json.loads(out.strip())
                apps = data.get("apps") or []
                baly = next((a for a in apps if a.get("package") == "app.baly.passenger"), None)
                issues = []
                if not data.get("ok") or len(apps) < 5:
                    issues.append(f"ok={data.get('ok')} count={len(apps)}")
                if not baly:
                    issues.append("app.baly.passenger not found in list-apps --filter user")
                else:
                    if not baly.get("in_omk") or (baly.get("omk_keys") or 0) < 1:
                        issues.append(f"baly OMK fields bad: in_omk={baly.get('in_omk')} omk_keys={baly.get('omk_keys')}")
                    if not baly.get("in_vector"):
                        issues.append("baly in_vector!=true")
                if issues:
                    self.record("device.list_apps", False, "; ".join(issues))
                else:
                    self.record(
                        "device.list_apps",
                        True,
                        f"{len(apps)} user apps listed in {dt:.2f}s (baly uid={baly['uid']}, in_omk=true, omk_keys={baly['omk_keys']}, in_vector=true)",
                    )
            except Exception as exc:
                self.record("device.list_apps", False, f"Invalid JSON (rc={rc}): {exc} | raw={out[:300]!r}")

            # 3.7 self-test
            rc, out, err = run_remote(f"{ctl} self-test", timeout=25)
            try:
                data = json.loads(out.strip())
                checks = data.get("checks") or []
                failed_chks = [c["name"] for c in checks if not c.get("ok")]
                if not data.get("ok") or failed_chks:
                    self.record("device.self_test", False, f"ok={data.get('ok')} failed_checks={failed_chks}")
                else:
                    self.record("device.self_test", True, f"All {len(checks)}/{len(checks)} on-device diagnostics passed")
            except Exception as exc:
                self.record("device.self_test", False, f"Invalid JSON (rc={rc}): {exc} | raw={out[:300]!r}")

            # 3.8 vector-list & vault-status (v1.0.1)
            rc, out, err = run_remote(f"{ctl} vector-list", timeout=15)
            try:
                vl = json.loads(out.strip())
                if not vl.get("ok") or not vl.get("vector_gms_safe"):
                    self.record("device.vector_list", False, f"ok={vl.get('ok')} gms_safe={vl.get('vector_gms_safe')} raw={out[:200]!r}")
                else:
                    self.record("device.vector_list", True, f"count={vl.get('count')}, orphans={vl.get('orphan_vector_scope')}, gms_safe=true")
            except Exception as exc:
                self.record("device.vector_list", False, f"Invalid JSON (rc={rc}): {exc} | raw={out[:200]!r}")

            rc, out, err = run_remote(f"{ctl} vault-status /sdcard/Download/VDKeyVault", timeout=15)
            try:
                vs = json.loads(out.strip())
                if not vs.get("ok") or vs.get("status") not in {"synced", "missing_vault", "out_of_sync", "omk_missing"}:
                    self.record("device.vault_status", False, f"raw={out[:200]!r}")
                else:
                    self.record("device.vault_status", True, f"status={vs.get('status')}, in_sync={vs.get('in_sync')}, sys_keys={vs.get('system_key_count')}")
            except Exception as exc:
                self.record("device.vault_status", False, f"Invalid JSON (rc={rc}): {exc} | raw={out[:200]!r}")

        finally:
            cl = subprocess.run(
                [ssh, "-o", "ConnectTimeout=8", "-o", "BatchMode=yes", "phone",
                 f"rm -rf {remote_dir} && [ ! -e {remote_dir} ] && echo CLEANED"],
                capture_output=True, text=True, timeout=15,
            )
            cleaned = cl.returncode == 0 and "CLEANED" in cl.stdout
            self.record("device.cleanup_tmp", cleaned, f"{remote_dir} removed cleanly" if cleaned else f"Cleanup warning: {cl.stderr.strip()}")

    def summary(self) -> int:
        passed = sum(1 for _, ok, _ in self.results if ok)
        total = len(self.results)
        failed = [(n, d) for n, ok, d in self.results if not ok]
        print("-" * 72)
        print(f"VD-KeyVault Verification Summary: {passed}/{total} checks passed")
        if failed:
            print("FAILED CHECKS:")
            for n, d in failed:
                print(f"  - {n}: {d}")
            return 1
        return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="VD-KeyVault End-to-End Verification Suite")
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--skip-device", action="store_true", help="Skip live Android 17 phone checks (CI mode)")
    parser.add_argument("--skip-unit", action="store_true", help="Skip unittest modules")
    args = parser.parse_args(argv)

    v = Verifier(args.repo)
    v.check_lf_line_endings()
    v.check_no_vdlu_updater()
    v.check_shell_syntax_and_lint()
    v.check_js_and_i18n()
    v.check_api_ctl_dispatch_parity()
    v.check_binaries_provenance_and_apk()
    if not args.skip_unit:
        v.run_unit_tests()
    v.check_packaging_e2e()
    if not args.skip_device:
        v.check_live_android17_readonly()
    return v.summary()


if __name__ == "__main__":
    raise SystemExit(main())
