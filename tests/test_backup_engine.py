#!/usr/bin/env python3
"""Comprehensive unit & end-to-end simulation test suite for VD-KeyVault
Backup, Storage, and Async Job Engine:
  - common/vdkv-storage.sh
  - common/vdkv-backup.sh
  - common/vdkv-jobs.sh

Runs natively on Linux/CI (sh/bash) and Windows (Git Bash sh.exe) without
requiring an Android device.
"""

from __future__ import annotations

import hashlib
import io
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
COMMON_DIR = REPO_ROOT / "common"
STORAGE_SH = COMMON_DIR / "vdkv-storage.sh"
BACKUP_SH = COMMON_DIR / "vdkv-backup.sh"
JOBS_SH = COMMON_DIR / "vdkv-jobs.sh"


def find_posix_sh() -> str:
    """Locate a POSIX sh binary (Git Bash sh.exe on Windows, /bin/sh on POSIX)."""
    if os.name == "nt":
        candidates = [
            r"C:\Program Files\Git\bin\sh.exe",
            r"C:\Program Files\Git\usr\bin\sh.exe",
            r"C:\Program Files (x86)\Git\bin\sh.exe",
        ]
        for c in candidates:
            if os.path.isfile(c):
                return c
        found = shutil.which("sh")
        if found:
            return found
        raise RuntimeError("No POSIX sh.exe found on Windows (install Git Bash)")
    return shutil.which("sh") or "/bin/sh"


def find_bash() -> str | None:
    if os.name == "nt":
        for c in (r"C:\Program Files\Git\bin\bash.exe", r"C:\Program Files\Git\usr\bin\bash.exe"):
            if os.path.isfile(c):
                return c
    return shutil.which("bash")


POSIX_SH = find_posix_sh()
BASH_BIN = find_bash()


def to_posix(p: Path | str) -> str:
    """Convert a host filesystem path to a POSIX path understood by Git Bash / Linux sh."""
    s = str(p)
    if os.name == "nt":
        s = s.replace("\\", "/")
        m = re.match(r"^([A-Za-z]):/(.*)$", s)
        if m:
            return f"/{m.group(1).lower()}/{m.group(2)}"
    return s


def make_tar_gz(out_path: Path, entries: dict[str, bytes]) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(out_path, "w:gz") as tf:
        for name, data in entries.items():
            info = tarfile.TarInfo(name=name)
            info.size = len(data)
            info.mode = 0o644
            tf.addfile(info, io.BytesIO(data))


def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest().lower()


class BackupEngineTestBase(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="vdkv_test_"))
        self.state_dir = self.tmp / "state"
        self.config_file = self.state_dir / "config"
        self.jobs_dir = self.state_dir / "jobs"
        self.staging_dir = self.state_dir / "staging"
        self.post_fs_script = self.tmp / "post-fs-data.d" / "99-vdkv-apply.sh"
        self.tmp_work = self.tmp / "tmp"
        self.backup_root = self.tmp / "backups"
        self.ce_root = self.tmp / "data_ce"
        self.de_root = self.tmp / "data_de"
        self.ext_data_root = self.tmp / "ext_data"
        self.ext_obb_root = self.tmp / "ext_obb"
        self.ext_media_root = self.tmp / "ext_media"
        self.omk_dir = self.tmp / "omk"
        self.packages_list = self.tmp / "packages.list"
        self.mock_bin = self.tmp / "mock_bin"

        for d in (
            self.state_dir,
            self.jobs_dir,
            self.staging_dir,
            self.tmp_work,
            self.backup_root,
            self.ce_root,
            self.de_root,
            self.ext_data_root,
            self.ext_obb_root,
            self.ext_media_root,
            self.omk_dir,
            self.mock_bin,
        ):
            d.mkdir(parents=True, exist_ok=True)

        # Build isolated fake MODDIR referencing our real scripts under test
        self.fake_moddir = self.tmp / "moddir"
        (self.fake_moddir / "common").mkdir(parents=True, exist_ok=True)
        for name in ("vdkv-storage.sh", "vdkv-backup.sh", "vdkv-jobs.sh"):
            shutil.copy2(COMMON_DIR / name, self.fake_moddir / "common" / name)

        self.pm_log = self.tmp / "pm.log"
        self.am_log = self.tmp / "am.log"
        self.mock_pm = self.mock_bin / "mock_pm.sh"
        self.mock_am = self.mock_bin / "mock_am.sh"
        self.mock_dumpsys = self.mock_bin / "mock_dumpsys.sh"
        self.mock_restorecon = self.mock_bin / "mock_restorecon.sh"

        self._write_executable(
            self.mock_am,
            f"#!/bin/sh\necho \"$@\" >> \"{to_posix(self.am_log)}\"\nexit 0\n",
        )
        self._write_executable(
            self.mock_dumpsys,
            "#!/bin/sh\necho '    versionCode=42100 minSdk=29 targetSdk=35'\necho '    versionName=4.2.1'\nexit 0\n",
        )
        self._write_executable(
            self.mock_restorecon,
            "#!/bin/sh\nexit 0\n",
        )

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _write_executable(self, path: Path, content: str) -> None:
        path.write_bytes(content.encode("utf-8"))
        try:
            path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        except OSError:
            pass

    def base_env(self, extra: dict[str, str] | None = None) -> dict[str, str]:
        env = os.environ.copy()
        if os.name == "nt":
            git_usr_bin = r"C:\Program Files\Git\usr\bin"
            git_bin = r"C:\Program Files\Git\bin"
            env["PATH"] = f"{git_usr_bin};{git_bin};" + env.get("PATH", "")
        env.update(
            {
                "VDKV_MODDIR": to_posix(self.fake_moddir),
                "VDKV_STATE_DIR": to_posix(self.state_dir),
                "VDKV_CONFIG_FILE": to_posix(self.config_file),
                "VDKV_JOBS_DIR": to_posix(self.jobs_dir),
                "VDKV_STAGING_DIR": to_posix(self.staging_dir),
                "VDKV_POST_FS_SCRIPT": to_posix(self.post_fs_script),
                "VDKV_TMP_DIR": to_posix(self.tmp_work),
                "VDKV_DATA_CE_ROOT": to_posix(self.ce_root),
                "VDKV_DATA_DE_ROOT": to_posix(self.de_root),
                "VDKV_EXT_DATA_ROOT": to_posix(self.ext_data_root),
                "VDKV_EXT_OBB_ROOT": to_posix(self.ext_obb_root),
                "VDKV_EXT_MEDIA_ROOT": to_posix(self.ext_media_root),
                "VDKV_OMK_DIR": to_posix(self.omk_dir),
                "VDKV_PACKAGES_LIST": to_posix(self.packages_list),
                "VDKV_FUSE_BYPASS": "0",
                "VDKV_AM_CMD": to_posix(self.mock_am),
                "VDKV_DUMPSYS_CMD": to_posix(self.mock_dumpsys),
                "VDKV_RESTORECON_BIN": to_posix(self.mock_restorecon),
                "VDKV_JOBS_SCRIPT": to_posix(self.fake_moddir / "common" / "vdkv-jobs.sh"),
            }
        )
        if self.mock_pm.exists():
            env["VDKV_PM_CMD"] = to_posix(self.mock_pm)
        if extra:
            env.update(extra)
        return env

    def run_sh(
        self,
        script: Path,
        args: list[str],
        *,
        env_extra: dict[str, str] | None = None,
        timeout: float = 30.0,
    ) -> tuple[int, str, str]:
        cmd = [POSIX_SH, to_posix(script), *args]
        res = subprocess.run(
            cmd,
            env=self.base_env(env_extra),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
        )
        return res.returncode, res.stdout.strip(), res.stderr.strip()

    def run_json(
        self,
        script: Path,
        args: list[str],
        *,
        env_extra: dict[str, str] | None = None,
        timeout: float = 30.0,
    ) -> tuple[int, dict]:
        rc, out, err = self.run_sh(script, args, env_extra=env_extra, timeout=timeout)
        self.assertTrue(out, f"Empty stdout from {script.name} {args}; rc={rc}; stderr={err}")
        try:
            data = json.loads(out)
        except json.JSONDecodeError as exc:
            self.fail(f"Invalid JSON from {script.name} {args}: {exc}\nSTDOUT:\n{out}\nSTDERR:\n{err}")
        return rc, data


class TestStaticSyntaxAndHygiene(unittest.TestCase):
    def test_shell_syntax_lf_and_safety_rules(self) -> None:
        scripts = [STORAGE_SH, BACKUP_SH, JOBS_SH]
        for script in scripts:
            raw = script.read_bytes()
            self.assertNotIn(b"\r\n", raw, f"{script.name} contains CRLF line endings!")
            self.assertTrue(raw.startswith(b"#!/system/bin/sh\n"), f"{script.name} bad shebang")

            res = subprocess.run([POSIX_SH, "-n", to_posix(script)], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"sh -n failed on {script.name}: {res.stderr}")

            if BASH_BIN:
                bres = subprocess.run([BASH_BIN, "-n", to_posix(script)], capture_output=True, text=True)
                self.assertEqual(bres.returncode, 0, f"bash -n failed on {script.name}: {bres.stderr}")

            # Verify no forbidden global LD_LIBRARY_PATH export, no install-multiple, no pidof
            for lineno, line in enumerate(raw.decode("utf-8").splitlines(), 1):
                stripped = line.strip()
                if stripped.startswith("#"):
                    continue
                self.assertNotIn(
                    "export LD_LIBRARY_PATH",
                    stripped,
                    f"{script.name}:{lineno} must never globally export LD_LIBRARY_PATH",
                )
                self.assertNotIn(
                    "install-multiple",
                    stripped,
                    f"{script.name}:{lineno} must never use pm install-multiple",
                )
                self.assertNotRegex(
                    stripped,
                    r"\bpidof\b",
                    f"{script.name}:{lineno} must never call pidof (D-state hang risk)",
                )


class TestStorageEngine(BackupEngineTestBase):
    def test_config_get_and_set(self) -> None:
        rc, data = self.run_json(STORAGE_SH, ["config-get"])
        self.assertEqual(rc, 0)
        self.assertTrue(data["ok"])
        self.assertEqual(data["backup_root"], "/sdcard/Download/VDKeyVault")
        self.assertIn("/sdcard/Download/Hf", data["favorites"])
        self.assertEqual(data["compression"], "zstd")

        # Update config values
        custom_root = to_posix(self.backup_root)
        rc, upd = self.run_json(
            STORAGE_SH,
            [
                "config-set",
                "--backup-root",
                custom_root,
                "--compression",
                "gzip",
                "--keep-snapshots",
                "7",
                "--language",
                "ar",
                "--theme",
                "dark",
                "--add-favorite",
                custom_root,
            ],
        )
        self.assertEqual(rc, 0)
        self.assertTrue(upd["ok"])
        self.assertEqual(upd["backup_root"], custom_root)
        self.assertEqual(upd["compression"], "gzip")
        self.assertEqual(upd["keep_snapshots"], 7)
        self.assertEqual(upd["language"], "ar")
        self.assertEqual(upd["theme"], "dark")
        self.assertIn(custom_root, upd["favorites"])

        # Remove favorite
        rc, rm_res = self.run_json(STORAGE_SH, ["config-set", "--remove-favorite", "/sdcard/Download/Hf"])
        self.assertEqual(rc, 0)
        self.assertNotIn("/sdcard/Download/Hf", rm_res["favorites"])

        # Invalid compression rejected
        rc, bad = self.run_json(STORAGE_SH, ["config-set", "--compression", "lzma99"])
        self.assertNotEqual(rc, 0)
        self.assertFalse(bad["ok"])

    def test_path_traversal_rejection(self) -> None:
        bad_paths = [
            "../etc/passwd",
            "/sdcard/Download/../../etc",
            "/sdcard/Download/..",
            "relative/path",
            r"/sdcard/Download\..\..\etc",
        ]
        for bp in bad_paths:
            rc, data = self.run_json(STORAGE_SH, ["browse-dir", bp])
            self.assertNotEqual(rc, 0, f"browse-dir accepted unsafe path: {bp}")
            self.assertFalse(data["ok"])
            self.assertEqual(data["error"], "invalid_path")

            rc2, data2 = self.run_json(STORAGE_SH, ["scan-backups", bp])
            self.assertNotEqual(rc2, 0, f"scan-backups accepted unsafe path: {bp}")
            self.assertFalse(data2["ok"])
            self.assertEqual(data2["error"], "invalid_path")

            rc3, data3 = self.run_json(STORAGE_SH, ["config-set", "--backup-root", bp])
            self.assertNotEqual(rc3, 0, f"config-set accepted unsafe path: {bp}")
            self.assertFalse(data3["ok"])

    def test_browse_dir_and_format_detection(self) -> None:
        base = self.tmp / "storage_sim"
        vdkv_dir = base / "VDKeyVault"
        neo_dir = base / "Hf"
        mixed_dir = base / "Mixed"
        empty_dir = base / "PlainDocs"
        hidden_dir = base / ".thumbnails"
        lost_dir = base / "LOST.DIR"

        for d in (vdkv_dir, neo_dir, mixed_dir, empty_dir, hidden_dir, lost_dir):
            d.mkdir(parents=True, exist_ok=True)

        # Populate VDKeyVault
        s1 = vdkv_dir / "app.baly.passenger" / "2026-12-12_10-00-00"
        s1.mkdir(parents=True)
        (s1 / "manifest.json").write_text('{"package":"app.baly.passenger","parts":["apk","data"]}', encoding="utf-8")

        # Populate Neo Backup (real v8 sibling .properties layout!)
        n1 = neo_dir / "ai.perplexity.app.android" / "2026-12-04-09-05-17-282-user_0"
        n1.mkdir(parents=True)
        (n1 / "data.tar.zst").write_bytes(b"fakezst")
        (neo_dir / "ai.perplexity.app.android" / "2026-12-04-09-05-17-282-user_0.properties").write_text(
            '{"packageName":"ai.perplexity.app.android","packageLabel":"Perplexity","versionName":"2.98.0","versionCode":260653}',
            encoding="utf-8",
        )

        # Populate Mixed
        m1 = mixed_dir / "com.demo.vdkv" / "2026-12-10_08-00-00"
        m1.mkdir(parents=True)
        (m1 / "manifest.json").write_text('{"package":"com.demo.vdkv"}', encoding="utf-8")
        m2 = mixed_dir / "com.demo.neo" / "2026-12-01-12-00-00-000-user_0"
        m2.mkdir(parents=True)
        (m2 / "data.tar.zst").write_bytes(b"fakezst")

        rc, res = self.run_json(STORAGE_SH, ["browse-dir", to_posix(base)])
        self.assertEqual(rc, 0)
        self.assertTrue(res["ok"])
        self.assertTrue(res["writable"])
        self.assertGreater(res["free_bytes"], 0)
        self.assertEqual(res["detected_format"], "empty")

        sub_map = {s["name"]: s["detected_format"] for s in res["subdirectories"]}
        self.assertNotIn(".thumbnails", sub_map)
        self.assertNotIn("LOST.DIR", sub_map)
        self.assertEqual(sub_map["VDKeyVault"], "vdkv")
        self.assertEqual(sub_map["Hf"], "neobackup")
        self.assertEqual(sub_map["Mixed"], "mixed")
        self.assertEqual(sub_map["PlainDocs"], "empty")

        # Browse inside Hf directly
        rc, hf_res = self.run_json(STORAGE_SH, ["browse-dir", to_posix(neo_dir)])
        self.assertEqual(rc, 0)
        self.assertEqual(hf_res["detected_format"], "neobackup")
        self.assertEqual(hf_res["neobackup_app_count"], 1)
        self.assertEqual(hf_res["snapshot_count"], 1)

    def test_scan_backups_discovers_vdkv_multi_snapshot_and_neobackup(self) -> None:
        root = self.tmp / "mixed_scan"
        (root / "_omk_vault").mkdir(parents=True)
        # Non-package junk folders like in /sdcard/Download/Hf (must be ignored!)
        (root / "Locl" / "com.ignored.app" / "0").mkdir(parents=True)
        (root / "Music").mkdir(parents=True)

        # 1. VD-KeyVault app with 2 chronological snapshots
        for sid, ts, lbl in [
            ("2026-12-10_09-00-00", "2026-12-10T09:00:00Z", "older"),
            ("2026-12-12_18-30-00_preformat", "2026-12-12T18:30:00Z", "preformat"),
        ]:
            sd = root / "app.baly.passenger" / sid
            (sd / "apk").mkdir(parents=True)
            (sd / "apk" / "base.apk").write_bytes(b"APKBASE")
            (sd / "apk" / "split_config.arm64_v8a.apk").write_bytes(b"SPLIT1")
            (sd / "data.tar.zst").write_bytes(b"DATAZST")
            (sd / "keystore_rows.sqlite").write_bytes(b"SQLITE")
            (sd / "ssaid.json").write_text('{"ssaid":"deadbeef"}', encoding="utf-8")
            (sd / "manifest.json").write_text(
                json.dumps(
                    {
                        "schema_version": 1,
                        "format": "vdkv",
                        "package": "app.baly.passenger",
                        "app_label": "Baly",
                        "snapshot_id": sid,
                        "label": lbl,
                        "timestamp": ts,
                        "version_name": "4.2.1",
                        "version_code": 421,
                        "old_uid": 10355,
                        "compression": "zstd",
                        "split_count": 1,
                        "size_bytes": 123456,
                        "parts": ["apk", "data", "keystore", "ssaid"],
                    }
                ),
                encoding="utf-8",
            )

        # 2. Neo Backup v8 app with sibling .properties JSON (exact real Hf format!)
        nsid = "2026-12-04-09-05-17-282-user_0"
        nsd = root / "ai.perplexity.app.android" / nsid
        nsd.mkdir(parents=True)
        (nsd / "base.apk").write_bytes(b"NEOBASE")
        (nsd / "split_config.arm64_v8a.apk").write_bytes(b"NEOSPLIT1")
        (nsd / "split_config.xxxhdpi.apk").write_bytes(b"NEOSPLIT2")
        (nsd / "data.tar.zst").write_bytes(b"NEODATA")
        (nsd / "device_protected_files.tar.zst").write_bytes(b"NEODE")
        (nsd / "external_files.tar.zst").write_bytes(b"NEOEXT")
        (root / "ai.perplexity.app.android" / f"{nsid}.properties").write_text(
            json.dumps(
                {
                    "packageName": "ai.perplexity.app.android",
                    "packageLabel": "Perplexity",
                    "versionName": "2.98.0",
                    "versionCode": 260653,
                    "backupDate": "2026-12-04T09:05:17.282058",
                    "compressionType": "zst",
                    "size": 193393906,
                }
            ),
            encoding="utf-8",
        )

        # 3. Neo Backup legacy app with inside-dir key=value .properties
        lsid = "2026-08-05-19-39-07-157-user_0"
        lsd = root / "com.legacy.neo" / lsid
        lsd.mkdir(parents=True)
        (lsd / "data.tar.gz").write_bytes(b"LEGACYDATA")
        (lsd / "backup.properties").write_text(
            "packageLabel=LegacyApp\nversionName=1.0.2\nversionCode=12\ncompressionType=gz\n",
            encoding="utf-8",
        )

        rc, res = self.run_json(STORAGE_SH, ["scan-backups", to_posix(root)])
        self.assertEqual(rc, 0)
        self.assertTrue(res["ok"])
        self.assertTrue(res["has_omk_vault"])
        self.assertEqual(res["detected_format"], "mixed")
        self.assertEqual(res["app_count"], 3)
        self.assertEqual(res["snapshot_count"], 4)

        by_pkg = {a["package"]: a for a in res["apps"]}
        self.assertIn("app.baly.passenger", by_pkg)
        self.assertIn("ai.perplexity.app.android", by_pkg)
        self.assertIn("com.legacy.neo", by_pkg)

        baly = by_pkg["app.baly.passenger"]
        self.assertEqual(baly["snapshot_count"], 2)
        self.assertEqual(baly["snapshots"][0]["id"], "2026-12-12_18-30-00_preformat")
        self.assertEqual(baly["snapshots"][0]["format"], "vdkv")
        self.assertTrue(baly["snapshots"][0]["has_keystore"])
        self.assertTrue(baly["snapshots"][0]["has_ssaid"])

        perp = by_pkg["ai.perplexity.app.android"]
        self.assertEqual(perp["label"], "Perplexity")
        self.assertEqual(perp["formats"], ["neobackup"])
        psnap = perp["snapshots"][0]
        self.assertEqual(psnap["format"], "neobackup")
        self.assertEqual(psnap["version_name"], "2.98.0")
        self.assertEqual(psnap["version_code"], 260653)
        self.assertEqual(psnap["size_bytes"], 193393906)
        self.assertEqual(psnap["split_count"], 2)
        self.assertEqual(psnap["compression"], "zstd")
        self.assertTrue(psnap["has_apk"])
        self.assertTrue(psnap["has_data"])
        self.assertTrue(psnap["has_de"])
        self.assertTrue(psnap["has_ext"])

        leg = by_pkg["com.legacy.neo"]
        self.assertEqual(leg["label"], "LegacyApp")
        self.assertEqual(leg["snapshots"][0]["compression"], "gzip")


class TestBackupAndRestoreEngine(BackupEngineTestBase):
    def _setup_synthetic_app(self, pkg: str = "app.baly.passenger", uid: int = 10355) -> dict[str, Path]:
        apk_dir = self.tmp / "apks" / f"~~Up0qKYHE==/{pkg}-azKd=="
        apk_dir.mkdir(parents=True, exist_ok=True)
        base_apk = apk_dir / "base.apk"
        split1 = apk_dir / "split_config.arm64_v8a.apk"
        split2 = apk_dir / "split_config.xxhdpi.apk"
        base_apk.write_bytes(b"BASE_APK_CONTENT_0123456789" * 100)
        split1.write_bytes(b"SPLIT_ARM64_CONTENT" * 50)
        split2.write_bytes(b"SPLIT_XXHDPI_CONTENT" * 20)

        # CE data with files, no_backup (MUST preserve), cache & code_cache (MUST exclude)
        ce = self.ce_root / pkg
        (ce / "files").mkdir(parents=True, exist_ok=True)
        (ce / "no_backup").mkdir(parents=True, exist_ok=True)
        (ce / "cache").mkdir(parents=True, exist_ok=True)
        (ce / "code_cache").mkdir(parents=True, exist_ok=True)
        (ce / "files" / "session.json").write_text('{"token":"secret_ok"}', encoding="utf-8")
        (ce / "no_backup" / "tink_keyset.bin").write_bytes(b"\x01\x02TINK_KEYSET_SECRET")
        (ce / "cache" / "junk.tmp").write_bytes(b"EXCLUDE_ME_CACHE")
        (ce / "code_cache" / "jit.tmp").write_bytes(b"EXCLUDE_ME_CODE_CACHE")
        # Create a fake lib dir or symlink (must be excluded from archive)
        (ce / "lib").mkdir(exist_ok=True)
        (ce / "lib" / "dummy.so").write_bytes(b"DO_NOT_ARCHIVE_LIB")

        # DE data
        de = self.de_root / pkg
        (de / "shared_prefs").mkdir(parents=True, exist_ok=True)
        (de / "shared_prefs" / "boot.xml").write_text("<map><int name='ok' value='1'/></map>", encoding="utf-8")

        # External data & OBB
        ext_d = self.ext_data_root / pkg / "files"
        ext_d.mkdir(parents=True, exist_ok=True)
        (ext_d / "media_note.txt").write_text("ext_payload", encoding="utf-8")
        ext_o = self.ext_obb_root / pkg
        ext_o.mkdir(parents=True, exist_ok=True)
        (ext_o / "main.1.obb").write_bytes(b"OBB_DATA_BYTES")

        # packages.list entry
        with open(self.packages_list, "a", encoding="utf-8") as f:
            f.write(f"{pkg} {uid} 0 /data/user/0/{pkg} default:targetSdkVersion=35 none 0 1\n")

        # Mock pm script supporting list packages, path, install-create/write/commit/abandon
        pm_script = f"""#!/bin/sh
echo "PM: $@" >> "{to_posix(self.pm_log)}"
case "$1" in
  list)
    if [ "$2" = "packages" ] && [ "$3" = "-3" ]; then
      echo "package:{pkg}"
      echo "package:com.example.second"
    elif [ "$2" = "packages" ] && [ "$3" = "-f" ] && [ "$4" = "-U" ]; then
      echo "package:{to_posix(base_apk)}={pkg} uid:{uid}"
      echo "package:/data/app/~~XYZ==/com.example.second-123==/base.apk=com.example.second uid:10399"
      echo "package:/system_ext/priv-app/SystemUI/SystemUI.apk=com.android.systemui uid:10311"
    elif [ "$2" = "packages" ] && [ "$3" = "-U" ]; then
      echo "package:$4 uid:{uid}"
    fi
    exit 0
    ;;
  path)
    if [ "$2" = "{pkg}" ]; then
      echo "package:{to_posix(base_apk)}"
      echo "package:{to_posix(split1)}"
      echo "package:{to_posix(split2)}"
      exit 0
    fi
    exit 1
    ;;
  install-create)
    echo "Success: created install session [77421]"
    exit 0
    ;;
  install-write)
    # Drain stdin to verify streaming succeeds
    cat >/dev/null
    echo "Success: streamed APK"
    exit 0
    ;;
  install-commit)
    echo "Success"
    exit 0
    ;;
  install-abandon)
    echo "Abandoned"
    exit 0
    ;;
esac
exit 0
"""
        self._write_executable(self.mock_pm, pm_script)
        return {"base_apk": base_apk, "split1": split1, "split2": split2, "ce": ce, "de": de}

    def test_list_apps_single_pass_handles_base64_equals_and_filters(self) -> None:
        self._setup_synthetic_app()
        # Add injector.toml for OMK scoop fallback
        (self.omk_dir / "injector.toml").write_text(
            'version = 1\nscoop = ["app.baly.passenger"]\n', encoding="utf-8"
        )
        # Create one backup snapshot for app.baly.passenger
        sdir = self.backup_root / "app.baly.passenger" / "2026-12-12_12-00-00"
        sdir.mkdir(parents=True)
        (sdir / "manifest.json").write_text('{"package":"app.baly.passenger"}', encoding="utf-8")

        rc, all_res = self.run_json(BACKUP_SH, ["list-apps", "--filter", "all", "--root", to_posix(self.backup_root)])
        self.assertEqual(rc, 0)
        self.assertTrue(all_res["ok"])
        self.assertEqual(all_res["count"], 3)

        by_pkg = {a["package"]: a for a in all_res["apps"]}
        baly = by_pkg["app.baly.passenger"]
        # Critical check: Android 11+ '~~Up0qKYHE==/' path must NOT split on first '='!
        self.assertIn("~~Up0qKYHE==", baly["apk_path"])
        self.assertTrue(baly["apk_path"].endswith("/base.apk"))
        self.assertEqual(baly["uid"], 10355)
        self.assertFalse(baly["is_system"])
        self.assertTrue(baly["in_omk"])
        self.assertTrue(baly["has_backup"])
        self.assertEqual(baly["snapshot_count"], 1)

        # Verify filter=user, system, omk, backed_up
        _, user_res = self.run_json(BACKUP_SH, ["list-apps", "--filter", "user", "--root", to_posix(self.backup_root)])
        self.assertEqual(user_res["count"], 2)
        _, sys_res = self.run_json(BACKUP_SH, ["list-apps", "--filter", "system", "--root", to_posix(self.backup_root)])
        self.assertEqual(sys_res["count"], 1)
        self.assertEqual(sys_res["apps"][0]["package"], "com.android.systemui")
        _, omk_res = self.run_json(BACKUP_SH, ["list-apps", "--filter", "omk", "--root", to_posix(self.backup_root)])
        self.assertEqual(omk_res["count"], 1)
        self.assertEqual(omk_res["apps"][0]["package"], "app.baly.passenger")
        _, bkp_res = self.run_json(BACKUP_SH, ["list-apps", "--filter", "backed_up", "--root", to_posix(self.backup_root)])
        self.assertEqual(bkp_res["count"], 1)

    def test_multi_snapshot_backup_no_overwrite_and_manifest_integrity(self) -> None:
        self._setup_synthetic_app()

        # Backup #1 (default mode=new_snapshot)
        rc1, r1 = self.run_json(
            BACKUP_SH,
            [
                "backup-app",
                "app.baly.passenger",
                "--root",
                to_posix(self.backup_root),
                "--label",
                "first snap!",
                "--compression",
                "gzip",
                "--apk",
                "1",
                "--data",
                "1",
                "--ext",
                "1",
                "--de",
                "1",
                "--keystore",
                "0",
                "--accounts",
                "0",
                "--ssaid",
                "0",
            ],
        )
        self.assertEqual(rc1, 0)
        self.assertTrue(r1["ok"])
        self.assertEqual(r1["split_count"], 2)
        self.assertEqual(r1["label"], "first_snap")
        self.assertEqual(set(r1["parts"]), {"apk", "data", "de", "ext"})
        snap1_id = r1["snapshot_id"]
        snap1_dir = self.backup_root / "app.baly.passenger" / snap1_id
        self.assertTrue((snap1_dir / "manifest.json").is_file())

        # Validate manifest.json per-file SHA-256 checksums!
        manifest = json.loads((snap1_dir / "manifest.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["package"], "app.baly.passenger")
        self.assertEqual(manifest["old_uid"], 10355)
        self.assertEqual(manifest["version_name"], "4.2.1")
        self.assertEqual(manifest["version_code"], 42100)
        self.assertGreaterEqual(len(manifest["files"]), 6)
        for fentry in manifest["files"]:
            fpath = snap1_dir / fentry["path"]
            self.assertTrue(fpath.is_file(), f"Missing manifest file {fentry['path']}")
            self.assertEqual(fentry["size"], fpath.stat().st_size)
            self.assertEqual(fentry["sha256"], sha256_of(fpath))

        # Validate data.tar.gz preserves no_backup/ and excludes cache, code_cache, lib!
        with tarfile.open(snap1_dir / "data.tar.gz", "r:gz") as tf:
            names = [m.name.lstrip("./") for m in tf.getmembers()]
        self.assertTrue(any("no_backup/tink_keyset.bin" in n for n in names), f"no_backup missing: {names}")
        self.assertTrue(any("files/session.json" in n for n in names), f"files missing: {names}")
        self.assertFalse(any(n == "cache" or n.startswith("cache/") for n in names), f"cache leaked: {names}")
        self.assertFalse(any(n == "code_cache" or n.startswith("code_cache/") for n in names), f"code_cache leaked: {names}")
        self.assertFalse(any(n == "lib" or n.startswith("lib/") for n in names), f"lib leaked: {names}")

        # Backup #2 immediately (default mode=new_snapshot MUST NOT overwrite snap1!)
        rc2, r2 = self.run_json(
            BACKUP_SH,
            [
                "backup-app",
                "app.baly.passenger",
                "--root",
                to_posix(self.backup_root),
                "--compression",
                "gzip",
                "--keystore",
                "0",
                "--accounts",
                "0",
                "--ssaid",
                "0",
            ],
        )
        self.assertEqual(rc2, 0)
        self.assertNotEqual(r2["snapshot_id"], snap1_id)
        snaps = [p.name for p in (self.backup_root / "app.baly.passenger").iterdir() if p.is_dir()]
        self.assertEqual(len(snaps), 2, f"Expected 2 preserved snapshots, got {snaps}")

        # Backup #3 with explicit mode=overwrite_latest -> replaces ONLY latest, keeps snap1!
        rc3, r3 = self.run_json(
            BACKUP_SH,
            [
                "backup-app",
                "app.baly.passenger",
                "--root",
                to_posix(self.backup_root),
                "--mode",
                "overwrite_latest",
                "--compression",
                "gzip",
                "--keystore",
                "0",
                "--accounts",
                "0",
                "--ssaid",
                "0",
            ],
        )
        self.assertEqual(rc3, 0)
        snaps_after = sorted(p.name for p in (self.backup_root / "app.baly.passenger").iterdir() if p.is_dir())
        self.assertEqual(len(snaps_after), 2)
        self.assertIn(snap1_id, snaps_after)

    def test_restore_vdkv_split_apk_session_preserves_lib_and_checks_sha256(self) -> None:
        self._setup_synthetic_app()

        # Create clean snapshot first
        _, bres = self.run_json(
            BACKUP_SH,
            [
                "backup-app",
                "app.baly.passenger",
                "--root",
                to_posix(self.backup_root),
                "--compression",
                "gzip",
                "--ext",
                "1",
                "--de",
                "1",
                "--keystore",
                "0",
                "--accounts",
                "0",
                "--ssaid",
                "0",
            ],
        )
        sid = bres["snapshot_id"]

        # Wipe target CE/DE/Ext to simulate clean phone after Format Data, leaving a lib marker
        ce = self.ce_root / "app.baly.passenger"
        shutil.rmtree(ce)
        shutil.rmtree(self.de_root / "app.baly.passenger")
        shutil.rmtree(self.ext_data_root / "app.baly.passenger")
        shutil.rmtree(self.ext_obb_root / "app.baly.passenger")
        ce.mkdir(parents=True)
        (ce / "stale.txt").write_text("stale_should_be_cleared", encoding="utf-8")
        lib_dir = ce / "lib"
        lib_dir.mkdir()
        (lib_dir / "keep_me.so").write_bytes(b"NATIVE_LIB_PRESERVED")

        # Clear pm.log before restore
        self.pm_log.write_text("", encoding="utf-8")

        rc, rres = self.run_json(
            BACKUP_SH,
            [
                "restore-app",
                "app.baly.passenger",
                sid,
                "--root",
                to_posix(self.backup_root),
                "--apk",
                "1",
                "--data",
                "1",
                "--ext",
                "1",
                "--de",
                "1",
                "--keystore",
                "0",
                "--accounts",
                "0",
                "--ssaid",
                "0",
            ],
        )
        self.assertEqual(rc, 0)
        self.assertTrue(rres["ok"])
        self.assertEqual(rres["format"], "vdkv")
        self.assertEqual(set(rres["restored_parts"]), {"apk", "data", "de", "ext"})

        # Verify staged pm install-create / install-write (base + 2 splits) / install-commit!
        pmlog = self.pm_log.read_text(encoding="utf-8")
        self.assertIn("install-create -r -S ", pmlog)
        self.assertIn("install-write -S ", pmlog)
        self.assertIn("base.apk -", pmlog)
        self.assertIn("split_config.arm64_v8a.apk -", pmlog)
        self.assertIn("split_config.xxhdpi.apk -", pmlog)
        self.assertIn("install-commit 77421", pmlog)
        self.assertNotIn("install-multiple", pmlog)

        # Verify restored files + preserved lib + cleared stale file!
        self.assertFalse((ce / "stale.txt").exists())
        self.assertEqual((ce / "files" / "session.json").read_text(encoding="utf-8"), '{"token":"secret_ok"}')
        self.assertEqual((ce / "no_backup" / "tink_keyset.bin").read_bytes(), b"\x01\x02TINK_KEYSET_SECRET")
        self.assertTrue((ce / "lib" / "keep_me.so").is_file())
        self.assertTrue((self.de_root / "app.baly.passenger" / "shared_prefs" / "boot.xml").is_file())
        self.assertEqual(
            (self.ext_data_root / "app.baly.passenger" / "files" / "media_note.txt").read_text(encoding="utf-8"),
            "ext_payload",
        )
        self.assertEqual(
            (self.ext_obb_root / "app.baly.passenger" / "main.1.obb").read_bytes(),
            b"OBB_DATA_BYTES",
        )

        # Tamper with data.tar.gz -> restore MUST fail with checksum_mismatch!
        snap_dir = self.backup_root / "app.baly.passenger" / sid
        with open(snap_dir / "data.tar.gz", "ab") as f:
            f.write(b"CORRUPTED")
        rc_bad, bad_res = self.run_json(
            BACKUP_SH,
            ["restore-app", "app.baly.passenger", sid, "--root", to_posix(self.backup_root), "--verify", "1"],
        )
        self.assertNotEqual(rc_bad, 0)
        self.assertFalse(bad_res["ok"])
        self.assertEqual(bad_res["error"], "checksum_mismatch")

    def test_restore_neobackup_snapshot_and_tarslip_blocked(self) -> None:
        self._setup_synthetic_app("com.neo.demo", 10410)
        neo_root = self.tmp / "neo_root"
        sid = "2026-12-04-09-05-17-282-user_0"
        sdir = neo_root / "com.neo.demo" / sid
        sdir.mkdir(parents=True)
        (sdir / "base.apk").write_bytes(b"NEO_BASE_APK_BYTES")
        (sdir / "split_config.arm64_v8a.apk").write_bytes(b"NEO_SPLIT_APK_BYTES")
        make_tar_gz(sdir / "data.tar.gz", {"files/neo_ok.txt": b"from_neobackup"})
        make_tar_gz(sdir / "device_protected_files.tar.gz", {"files/de_neo.txt": b"de_from_neo"})
        make_tar_gz(sdir / "external_files.tar.gz", {"files/ext_neo.txt": b"ext_from_neo"})
        (neo_root / "com.neo.demo" / f"{sid}.properties").write_text(
            '{"packageName":"com.neo.demo","packageLabel":"NeoDemo","compressionType":"gz"}',
            encoding="utf-8",
        )

        rc, res = self.run_json(
            BACKUP_SH,
            ["restore-app", "com.neo.demo", sid, "--root", to_posix(neo_root)],
        )
        self.assertEqual(rc, 0)
        self.assertTrue(res["ok"])
        self.assertEqual(res["format"], "neobackup")
        self.assertEqual(
            (self.ce_root / "com.neo.demo" / "files" / "neo_ok.txt").read_bytes(), b"from_neobackup"
        )
        self.assertEqual(
            (self.de_root / "com.neo.demo" / "files" / "de_neo.txt").read_bytes(), b"de_from_neo"
        )
        self.assertEqual(
            (self.ext_data_root / "com.neo.demo" / "files" / "ext_neo.txt").read_bytes(), b"ext_from_neo"
        )

        # TarSlip attack test: archive containing ../pwned.txt MUST be rejected!
        evil_sid = "2026-12-05-00-00-00-000-user_0"
        evil_dir = neo_root / "com.neo.demo" / evil_sid
        evil_dir.mkdir(parents=True)
        make_tar_gz(evil_dir / "data.tar.gz", {"../pwned.txt": b"EVIL"})
        rc_evil, evil_res = self.run_json(
            BACKUP_SH,
            ["restore-app", "com.neo.demo", evil_sid, "--root", to_posix(neo_root), "--apk", "0"],
        )
        self.assertNotEqual(rc_evil, 0)
        self.assertFalse(evil_res["ok"])
        self.assertEqual(evil_res["error"], "unsafe_archive")
        self.assertFalse((self.ce_root / "pwned.txt").exists())

    def test_restore_keyvault_delegation_propagates_needs_reboot(self) -> None:
        self._setup_synthetic_app("app.baly.passenger", 10355)
        # Drop mock vdkv-keyvault.sh in fake_moddir/common/
        mock_kv = self.fake_moddir / "common" / "vdkv-keyvault.sh"
        self._write_executable(
            mock_kv,
            """#!/bin/sh
case "$1" in
  backup-app)
    snap="$3"
    echo "SQLITE" > "$snap/keystore_rows.sqlite"
    echo '{"keystore_entries":2}' > "$snap/omk_meta.json"
    echo '{"ssaid":"abcd1234"}' > "$snap/ssaid.json"
    echo '{"ok":true,"keystore_entries":2,"account_entries":0,"ssaid":"abcd1234","vault_updated":true}'
    exit 0
    ;;
  restore-app)
    echo '{"ok":true,"keystore_merged":2,"needs_reboot":true}'
    exit 0
    ;;
esac
exit 0
""",
        )

        rc1, bres = self.run_json(
            BACKUP_SH,
            [
                "backup-app",
                "app.baly.passenger",
                "--root",
                to_posix(self.backup_root),
                "--compression",
                "gzip",
                "--keystore",
                "1",
                "--accounts",
                "0",
                "--ssaid",
                "1",
            ],
        )
        self.assertEqual(rc1, 0)
        self.assertIn("keystore", bres["parts"])
        self.assertIn("ssaid", bres["parts"])

        rc2, rres = self.run_json(
            BACKUP_SH,
            [
                "restore-app",
                "app.baly.passenger",
                bres["snapshot_id"],
                "--root",
                to_posix(self.backup_root),
                "--keystore",
                "1",
                "--ssaid",
                "1",
            ],
        )
        self.assertEqual(rc2, 0)
        self.assertTrue(rres["ok"])
        self.assertTrue(rres["needs_reboot"])
        self.assertIn("keystore", rres["restored_parts"])
        self.assertIn("ssaid", rres["restored_parts"])

    def test_delete_snapshot_and_traversal_protection(self) -> None:
        root = self.tmp / "del_root"
        # Valid VD-KeyVault snapshot
        s1 = root / "app.baly.passenger" / "2026-12-12_01-00-00"
        s1.mkdir(parents=True)
        (s1 / "manifest.json").write_text('{"package":"app.baly.passenger"}', encoding="utf-8")

        # Valid Neo Backup snapshot + sibling .properties
        nsid = "2026-12-04-09-05-17-282-user_0"
        s2 = root / "ai.perplexity.app.android" / nsid
        s2.mkdir(parents=True)
        (s2 / "data.tar.zst").write_bytes(b"DATA")
        prop2 = root / "ai.perplexity.app.android" / f"{nsid}.properties"
        prop2.write_text("{}", encoding="utf-8")

        # Arbitrary non-snapshot dir MUST NOT be deleted
        non_snap = root / "com.fake.app" / "random_folder"
        non_snap.mkdir(parents=True)
        (non_snap / "notes.txt").write_text("important personal note", encoding="utf-8")

        # Traversal attempts MUST fail
        for args in [
            ["delete-snapshot", to_posix(root), "../../etc", "passwd"],
            ["delete-snapshot", to_posix(root), "app.baly.passenger", "../.."],
            ["delete-snapshot", to_posix(root), "app.baly.passenger", ".."],
            ["delete-snapshot", to_posix(root) + "/../del_root", "app.baly.passenger", "2026-12-12_01-00-00"],
            ["delete-snapshot", to_posix(root), "com.fake.app", "random_folder"],
        ]:
            rc, bad = self.run_json(BACKUP_SH, args)
            self.assertNotEqual(rc, 0, f"delete-snapshot unexpectedly allowed: {args}")
            self.assertFalse(bad["ok"])
        self.assertTrue((non_snap / "notes.txt").is_file())

        # Delete valid VD-KeyVault snapshot
        rc1, d1 = self.run_json(BACKUP_SH, ["delete-snapshot", to_posix(root), "app.baly.passenger", "2026-12-12_01-00-00"])
        self.assertEqual(rc1, 0)
        self.assertTrue(d1["ok"])
        self.assertFalse(s1.exists())

        # Delete valid Neo Backup snapshot + sibling .properties
        rc2, d2 = self.run_json(BACKUP_SH, ["delete-snapshot", to_posix(root), "ai.perplexity.app.android", nsid])
        self.assertEqual(rc2, 0)
        self.assertTrue(d2["ok"])
        self.assertFalse(s2.exists())
        self.assertFalse(prop2.exists())


class TestAsyncJobRunner(BackupEngineTestBase):
    REQUIRED_STATUS_FIELDS = {
        "ok",
        "job_id",
        "type",
        "state",
        "progress",
        "total_items",
        "done_items",
        "current_item",
        "needs_reboot",
        "started_at",
        "updated_at",
        "error",
        "log_tail",
    }

    def _setup_two_apps(self, slow_seconds: int = 0) -> None:
        for pkg, uid in [("app.baly.passenger", 10355), ("com.example.second", 10399)]:
            apk_dir = self.tmp / "apks" / pkg
            apk_dir.mkdir(parents=True, exist_ok=True)
            (apk_dir / "base.apk").write_bytes(f"APK_{pkg}".encode("utf-8"))
            ce = self.ce_root / pkg
            (ce / "files").mkdir(parents=True, exist_ok=True)
            (ce / "files" / "state.txt").write_text(f"state_{pkg}", encoding="utf-8")
            with open(self.packages_list, "a", encoding="utf-8") as f:
                f.write(f"{pkg} {uid} 0 /data/user/0/{pkg} default none 0 1\n")

        sleep_cmd = f"sleep {slow_seconds}" if slow_seconds > 0 else ":"
        self._write_executable(
            self.mock_pm,
            f"""#!/bin/sh
case "$1" in
  path)
    {sleep_cmd}
    echo "package:{to_posix(self.tmp / 'apks')}/$2/base.apk"
    exit 0
    ;;
  install-create) echo "Success: created install session [9901]"; exit 0 ;;
  install-write)  cat >/dev/null; echo "Success"; exit 0 ;;
  install-commit) echo "Success"; exit 0 ;;
  install-abandon) exit 0 ;;
esac
exit 0
""",
        )

    def test_async_backup_and_restore_jobs_end_to_end(self) -> None:
        self._setup_two_apps(slow_seconds=0)
        # Mock keyvault so restore triggers needs_reboot=true
        self._write_executable(
            self.fake_moddir / "common" / "vdkv-keyvault.sh",
            """#!/bin/sh
case "$1" in
  backup-app)
    echo '{"ssaid":"11223344"}' > "$3/ssaid.json"
    echo '{"ok":true,"keystore_entries":0,"account_entries":0,"ssaid":"11223344","vault_updated":false}'
    ;;
  restore-app)
    echo '{"ok":true,"ssaid_updated":true,"needs_reboot":true}'
    ;;
esac
exit 0
""",
        )

        payload_file = self.tmp / "backup_payload.json"
        payload_file.write_text(
            json.dumps(
                {
                    "root": to_posix(self.backup_root),
                    "mode": "new_snapshot",
                    "label": "async_test",
                    "compression": "gzip",
                    "apk": True,
                    "data": True,
                    "ext": False,
                    "de": False,
                    "keystore": False,
                    "accounts": False,
                    "ssaid": True,
                    "packages": ["app.baly.passenger", "com.example.second"],
                }
            ),
            encoding="utf-8",
        )

        t0 = time.monotonic()
        rc, started = self.run_json(JOBS_SH, ["job-start-backup", to_posix(payload_file)])
        elapsed = time.monotonic() - t0
        self.assertEqual(rc, 0)
        self.assertTrue(started["ok"])
        self.assertTrue(self.REQUIRED_STATUS_FIELDS.issubset(started.keys()))
        self.assertEqual(started["type"], "backup")
        self.assertEqual(started["total_items"], 2)
        self.assertLess(elapsed, 5.0, "job-start-backup blocked instead of returning asynchronously!")

        jid = started["job_id"]
        final = started
        deadline = time.monotonic() + 25.0
        while time.monotonic() < deadline:
            _, st = self.run_json(JOBS_SH, ["job-status", jid])
            self.assertTrue(self.REQUIRED_STATUS_FIELDS.issubset(st.keys()))
            final = st
            if st["state"] in ("done", "failed", "cancelled"):
                break
            time.sleep(0.25)

        self.assertEqual(final["state"], "done", f"Backup job did not finish cleanly: {final}")
        self.assertEqual(final["progress"], 100)
        self.assertEqual(final["done_items"], 2)
        self.assertEqual(final["error"], "")
        self.assertIn("Job finished successfully", final["log_tail"])

        # Verify job-list includes our job
        rc_l, jlist = self.run_json(JOBS_SH, ["job-list"])
        self.assertEqual(rc_l, 0)
        self.assertTrue(jlist["ok"])
        self.assertGreaterEqual(jlist["count"], 1)
        self.assertIn(jid, [j["job_id"] for j in jlist["jobs"]])

        # Find created snapshots via scan-backups and start an async restore job!
        _, scan = self.run_json(STORAGE_SH, ["scan-backups", to_posix(self.backup_root)])
        self.assertEqual(scan["app_count"], 2)
        restore_items = [
            {"package": a["package"], "snapshot_id": a["snapshots"][0]["id"], "root": to_posix(self.backup_root)}
            for a in scan["apps"]
        ]
        rpayload = self.tmp / "restore_payload.json"
        rpayload.write_text(
            json.dumps(
                {
                    "root": to_posix(self.backup_root),
                    "apk": 1,
                    "data": 1,
                    "ext": 0,
                    "de": 0,
                    "keystore": 0,
                    "accounts": 0,
                    "ssaid": 1,
                    "items": restore_items,
                }
            ),
            encoding="utf-8",
        )

        rc_r, rstart = self.run_json(JOBS_SH, ["job-start-restore", to_posix(rpayload)])
        self.assertEqual(rc_r, 0)
        self.assertEqual(rstart["type"], "restore")
        rjid = rstart["job_id"]

        rfinal = rstart
        deadline = time.monotonic() + 25.0
        while time.monotonic() < deadline:
            _, st = self.run_json(JOBS_SH, ["job-status", rjid])
            rfinal = st
            if st["state"] in ("done", "failed", "cancelled"):
                break
            time.sleep(0.25)

        self.assertEqual(rfinal["state"], "done", f"Restore job failed: {rfinal}")
        self.assertEqual(rfinal["progress"], 100)
        self.assertEqual(rfinal["done_items"], 2)
        self.assertTrue(rfinal["needs_reboot"], "needs_reboot=true was not propagated to job status!")

    def test_async_job_cancel_and_id_traversal_guard(self) -> None:
        self._setup_two_apps(slow_seconds=3)
        payload_file = self.tmp / "slow_payload.json"
        payload_file.write_text(
            json.dumps(
                {
                    "root": to_posix(self.backup_root),
                    "compression": "gzip",
                    "keystore": 0,
                    "accounts": 0,
                    "ssaid": 0,
                    "packages": ["app.baly.passenger", "com.example.second"],
                }
            ),
            encoding="utf-8",
        )

        rc, st = self.run_json(JOBS_SH, ["job-start-backup", to_posix(payload_file)])
        self.assertEqual(rc, 0)
        jid = st["job_id"]
        time.sleep(0.4)

        rc_c, cancelled = self.run_json(JOBS_SH, ["job-cancel", jid])
        self.assertEqual(rc_c, 0)
        self.assertTrue(cancelled["ok"])
        self.assertEqual(cancelled["state"], "cancelled")

        # Verify subsequent job-status remains cancelled
        time.sleep(0.3)
        _, after = self.run_json(JOBS_SH, ["job-status", jid])
        self.assertEqual(after["state"], "cancelled")

        # Path traversal in job_id MUST be rejected
        for bad_id in ("../evil", "../../etc", "foo/bar"):
            rc_b, bres = self.run_json(JOBS_SH, ["job-status", bad_id])
            self.assertNotEqual(rc_b, 0)
            self.assertFalse(bres["ok"])
            self.assertEqual(bres["error"], "invalid_job_id")

            rc_b2, bres2 = self.run_json(JOBS_SH, ["job-cancel", bad_id])
            self.assertNotEqual(rc_b2, 0)
            self.assertFalse(bres2["ok"])


class TestV101VerifySnapshotAndClearData(BackupEngineTestBase):
    def _seed_mock_pm(self) -> None:
        self._write_executable(
            self.mock_pm,
            f"""#!/bin/sh
cmd="$1"; shift
echo "$cmd $@" >> "{to_posix(self.pm_log)}"
case "$cmd" in
  list)
    if [ "$1" = "packages" ] && [ "$2" = "-3" ]; then
      echo "package:app.baly.passenger"
      exit 0
    fi
    echo "package:/data/app/~~a==/app.baly.passenger-b==/base.apk=app.baly.passenger uid:10367"
    echo "package:/system/priv-app/SystemApp/SystemApp.apk=com.vendor.sysapp uid:10055"
    echo "package:/system/priv-app/GmsCore/GmsCore.apk=com.google.android.gms uid:10118"
    exit 0
    ;;
  path)
    if [ "$1" = "app.baly.passenger" ]; then
      echo "package:{to_posix(self.tmp / 'src_apks' / 'base.apk')}"
      exit 0
    fi
    exit 1
    ;;
  clear)
    echo "Success"
    exit 0
    ;;
esac
exit 0
""",
        )

    def test_verify_snapshot_valid_tampered_vault_seed_and_neobackup(self) -> None:
        import sqlite3

        self._seed_mock_pm()
        src_apk = self.tmp / "src_apks" / "base.apk"
        src_apk.parent.mkdir(parents=True, exist_ok=True)
        src_apk.write_bytes(b"PK\x03\x04FAKE_BASE_APK_BYTES")

        data_dir = self.ce_root / "app.baly.passenger"
        (data_dir / "shared_prefs").mkdir(parents=True, exist_ok=True)
        (data_dir / "shared_prefs" / "auth.xml").write_text("<map><string name='t'>ok</string></map>", encoding="utf-8")
        self.packages_list.write_text("app.baly.passenger 10367 0 /data/user/0/app.baly.passenger\n", encoding="utf-8")

        rc, b = self.run_json(
            BACKUP_SH,
            [
                "backup-app",
                "app.baly.passenger",
                "--root", to_posix(self.backup_root),
                "--compression", "gzip",
                "--keystore", "0", "--accounts", "0", "--ssaid", "0",
            ],
        )
        self.assertEqual(rc, 0, b)
        sid = b["snapshot_id"]
        snap_dir = self.backup_root / "app.baly.passenger" / sid

        # 1. Valid VD-KeyVault snapshot passes verify-snapshot
        rc, vr = self.run_json(BACKUP_SH, ["verify-snapshot", to_posix(self.backup_root), "app.baly.passenger", sid])
        self.assertEqual(rc, 0, vr)
        self.assertTrue(vr["ok"])
        self.assertTrue(vr["valid"])
        self.assertEqual(vr["format"], "vdkv")
        self.assertGreaterEqual(vr["files_checked"], 2)
        self.assertEqual(vr["failed_files"], [])

        # 2. Add valid keystore_rows.sqlite + matching _omk_vault/config.toml -> valid=True & vault_seed_match=match
        vault_dir = self.backup_root / "_omk_vault"
        vault_dir.mkdir(parents=True, exist_ok=True)
        cfg_file = vault_dir / "config.toml"
        cfg_file.write_text('root_kek_seed = "MATCH_SEED"\n', encoding="utf-8")
        cfg_sha = sha256_of(cfg_file)
        ks_db = snap_dir / "keystore_rows.sqlite"
        con = sqlite3.connect(str(ks_db))
        con.execute("CREATE TABLE keyentry (id INTEGER PRIMARY KEY, alias BLOB)")
        con.execute("INSERT INTO keyentry VALUES (1, ?)", (b"k1",))
        con.commit()
        con.close()
        (snap_dir / "omk_meta.json").write_text(
            json.dumps({"package": "app.baly.passenger", "config_sha256": cfg_sha}),
            encoding="utf-8",
        )
        rc, vr_ok = self.run_json(BACKUP_SH, ["verify-snapshot", to_posix(self.backup_root), "app.baly.passenger", sid])
        self.assertEqual(rc, 0, vr_ok)
        self.assertTrue(vr_ok["valid"])
        self.assertEqual(vr_ok["keystore_integrity"], "ok")
        self.assertEqual(vr_ok["vault_seed_match"], "match")

        # 3. Mismatched _omk_vault/config.toml -> valid=False & vault_seed_match=mismatch!
        cfg_file.write_text('root_kek_seed = "WRONG_SEED"\n', encoding="utf-8")
        rc, vr_mis = self.run_json(BACKUP_SH, ["verify-snapshot", to_posix(self.backup_root), "app.baly.passenger", sid])
        self.assertEqual(rc, 0, vr_mis)
        self.assertFalse(vr_mis["valid"])
        self.assertEqual(vr_mis["vault_seed_match"], "mismatch")

        # Restore matching seed, then corrupt keystore_rows.sqlite with non-SQLite garbage -> corrupt!
        cfg_file.write_text('root_kek_seed = "MATCH_SEED"\n', encoding="utf-8")
        ks_db.write_bytes(b"NOT_A_VALID_SQLITE_DATABASE_HEADER")
        rc, vr_cor = self.run_json(BACKUP_SH, ["verify-snapshot", to_posix(self.backup_root), "app.baly.passenger", sid])
        self.assertEqual(rc, 0, vr_cor)
        self.assertFalse(vr_cor["valid"])
        self.assertEqual(vr_cor["keystore_integrity"], "corrupt")
        self.assertTrue(any("sqlite_corrupt" in f for f in vr_cor["failed_files"]))

        # Rebuild clean SQLite, then tamper with base.apk -> sha256_mismatch!
        ks_db.unlink()
        con2 = sqlite3.connect(str(ks_db))
        con2.execute("CREATE TABLE keyentry (id INTEGER PRIMARY KEY)")
        con2.commit()
        con2.close()
        (snap_dir / "apk" / "base.apk").write_bytes(b"TAMPERED_BYTES")
        rc, vr_bad = self.run_json(BACKUP_SH, ["verify-snapshot", to_posix(self.backup_root), "app.baly.passenger", sid])
        self.assertEqual(rc, 0, vr_bad)
        self.assertFalse(vr_bad["valid"])
        self.assertTrue(any("sha256_mismatch" in f for f in vr_bad["failed_files"]))

        # Empty snapshot directory -> valid=False (no_verifiable_files)
        empty_snap = self.backup_root / "com.empty.app" / "2026-12-10_00-00-00"
        empty_snap.mkdir(parents=True, exist_ok=True)
        rc, vr_emp = self.run_json(BACKUP_SH, ["verify-snapshot", to_posix(self.backup_root), "com.empty.app", "2026-12-10_00-00-00"])
        self.assertEqual(rc, 0, vr_emp)
        self.assertFalse(vr_emp["valid"])
        self.assertEqual(vr_emp["files_checked"], 0)

        # 4. Neo Backup snapshot verification (valid + TarSlip path traversal rejection!)
        neo_ok = self.backup_root / "com.neo.app" / "2026-12-10-18-00-00-user_0"
        make_tar_gz(neo_ok / "data.tar.gz", {"files/token.txt": b"hello"})
        rc, vneo = self.run_json(
            BACKUP_SH,
            ["verify-snapshot", to_posix(self.backup_root), "com.neo.app", "2026-12-10-18-00-00-user_0"],
        )
        self.assertEqual(rc, 0, vneo)
        self.assertTrue(vneo["valid"])
        self.assertEqual(vneo["format"], "neobackup")

        neo_evil = self.backup_root / "com.neo.evil" / "2026-12-10-19-00-00-user_0"
        make_tar_gz(neo_evil / "data.tar.gz", {"../../etc/evil": b"pwn"})
        rc, vevil = self.run_json(
            BACKUP_SH,
            ["verify-snapshot", to_posix(self.backup_root), "com.neo.evil", "2026-12-10-19-00-00-user_0"],
        )
        self.assertEqual(rc, 0, vevil)
        self.assertFalse(vevil["valid"])
        self.assertTrue(any("unsafe_path" in f for f in vevil["failed_files"]))

        # 5. Path traversal in snapshot_id rejected
        rc_t, vt = self.run_json(BACKUP_SH, ["verify-snapshot", to_posix(self.backup_root), "app.baly.passenger", "../escape"])
        self.assertNotEqual(rc_t, 0)
        self.assertFalse(vt["ok"])

        # 6. Regression: 0-byte keystore_rows.sqlite, empty-schema sqlite, empty manifest sha256,
        #    and Neo Backup .tar.gz with corrupted CRC32 trailer MUST all fail verify-snapshot!
        snap_edge = self.backup_root / "com.edge.verify" / "2026-12-18_12-00-00"
        snap_edge.mkdir(parents=True, exist_ok=True)
        (snap_edge / "data.tar.gz").write_bytes(b"DATA_NO_HASH")
        (snap_edge / "keystore_rows.sqlite").write_bytes(b"")  # 0-byte truncated SQLite
        (snap_edge / "manifest.json").write_text(
            json.dumps(
                {
                    "package": "com.edge.verify",
                    "files": [
                        {"path": "data.tar.gz", "size": 12, "sha256": ""},
                        {"path": "keystore_rows.sqlite", "size": 0, "sha256": sha256_of(snap_edge / "keystore_rows.sqlite")},
                    ],
                }
            ),
            encoding="utf-8",
            newline="\n",
        )
        rc_e, vre = self.run_json(
            BACKUP_SH, ["verify-snapshot", to_posix(self.backup_root), "com.edge.verify", "2026-12-18_12-00-00"]
        )
        self.assertEqual(rc_e, 0, vre)
        self.assertFalse(vre["valid"])
        self.assertEqual(vre["keystore_integrity"], "corrupt")
        self.assertTrue(any("missing_sha256" in f for f in vre["failed_files"]), vre)
        self.assertTrue(any("sqlite_empty" in f for f in vre["failed_files"]), vre)

        # Empty valid SQLite DB without keyentry table -> corrupt
        (snap_edge / "keystore_rows.sqlite").unlink()
        con_empty = sqlite3.connect(str(snap_edge / "keystore_rows.sqlite"))
        con_empty.execute("CREATE TABLE dummy (x INTEGER)")
        con_empty.commit()
        con_empty.close()
        (snap_edge / "manifest.json").write_text(
            json.dumps(
                {
                    "package": "com.edge.verify",
                    "files": [
                        {"path": "keystore_rows.sqlite", "size": (snap_edge / "keystore_rows.sqlite").stat().st_size, "sha256": sha256_of(snap_edge / "keystore_rows.sqlite")},
                    ],
                }
            ),
            encoding="utf-8",
            newline="\n",
        )
        rc_es, vres = self.run_json(
            BACKUP_SH, ["verify-snapshot", to_posix(self.backup_root), "com.edge.verify", "2026-12-18_12-00-00"]
        )
        self.assertEqual(rc_es, 0, vres)
        self.assertFalse(vres["valid"])
        self.assertEqual(vres["keystore_integrity"], "corrupt")
        self.assertTrue(any("missing_keyentry_table" in f for f in vres["failed_files"]), vres)

        # Neo Backup .tar.gz with corrupted gzip CRC32 trailer (masked if pipeline only checks tar!)
        neo_crc = self.backup_root / "com.neo.crcbad" / "2026-12-18-12-00-00-user_0"
        make_tar_gz(neo_crc / "data.tar.gz", {"files/session.txt": b"payload" * 100})
        raw_gz = (neo_crc / "data.tar.gz").read_bytes()
        (neo_crc / "data.tar.gz").write_bytes(raw_gz[:-4] + bytes([b ^ 0xFF for b in raw_gz[-4:]]))
        rc_crc, vcrc = self.run_json(
            BACKUP_SH, ["verify-snapshot", to_posix(self.backup_root), "com.neo.crcbad", "2026-12-18-12-00-00-user_0"]
        )
        self.assertEqual(rc_crc, 0, vcrc)
        self.assertFalse(vcrc["valid"], f"Corrupt gzip CRC32 trailer was not caught: {vcrc}")
        self.assertTrue(any("corrupt_archive" in f for f in vcrc["failed_files"]), vcrc)

    def test_clear_app_data_guards(self) -> None:
        self._seed_mock_pm()
        self.packages_list.write_text(
            "app.baly.passenger 10367 0 /data/user/0/app.baly.passenger\n"
            "com.vendor.sysapp 10055 0 /data/user/0/com.vendor.sysapp\n"
            "com.android.phone 1001 0 /data/user/0/com.android.phone\n",
            encoding="utf-8",
        )

        # 1. Protected GMS, Vector module, root managers blocked (rc=2)
        for blocked_pkg in (
            "com.google.android.gms",
            "com.google.android.gsf",
            "com.android.vending",
            "com.akram.portablekeystore",
            "me.weishu.kernelsu",
            "com.rifsxd.ksunext",
        ):
            rc, j = self.run_json(BACKUP_SH, ["clear-app-data", blocked_pkg])
            self.assertEqual(rc, 2, j)
            self.assertFalse(j["ok"])
            self.assertTrue(j["blocked"])

        # 2. System UID (<10000) and non-3rd-party system app blocked (rc=2)
        rc, j_uid = self.run_json(BACKUP_SH, ["clear-app-data", "com.android.phone"])
        self.assertEqual(rc, 2, j_uid)
        self.assertTrue(j_uid["blocked"])

        rc, j_sys = self.run_json(BACKUP_SH, ["clear-app-data", "com.vendor.sysapp"])
        self.assertEqual(rc, 2, j_sys)
        self.assertTrue(j_sys["blocked"])

        # 3. Valid 3rd-party user app succeeds and invokes pm clear
        rc, j_ok = self.run_json(BACKUP_SH, ["clear-app-data", "app.baly.passenger"])
        self.assertEqual(rc, 0, j_ok)
        self.assertTrue(j_ok["ok"])
        self.assertTrue(j_ok["cleared"])
        self.assertIn("clear app.baly.passenger", self.pm_log.read_text(encoding="utf-8"))

        # 4. Regression: FAIL-CLOSED when pm list packages -3 fails/returns empty (must NOT clear!)
        self.pm_log.write_text("", encoding="utf-8")
        self._write_executable(
            self.mock_pm,
            f"""#!/bin/sh
echo "PM: $@" >> "{to_posix(self.pm_log)}"
case "$1" in
  list) exit 1 ;;
  clear) echo "Success"; exit 0 ;;
esac
exit 0
""",
        )
        rc_fc, j_fc = self.run_json(BACKUP_SH, ["clear-app-data", "com.vendor.sysapp"])
        self.assertEqual(rc_fc, 2, j_fc)
        self.assertFalse(j_fc["ok"])
        self.assertTrue(j_fc["blocked"])
        self.assertEqual(j_fc["error"], "user_package_check_failed")
        self.assertNotIn("clear com.vendor.sysapp", self.pm_log.read_text(encoding="utf-8"))

        # 5. Regression: pm clear printing "Failed" with exit code 0 MUST fail!
        self._write_executable(
            self.mock_pm,
            """#!/bin/sh
case "$1" in
  list) echo "package:app.baly.passenger"; exit 0 ;;
  clear) echo "Failed"; exit 0 ;;
esac
exit 0
""",
        )
        rc_pf, j_pf = self.run_json(BACKUP_SH, ["clear-app-data", "app.baly.passenger"])
        self.assertNotEqual(rc_pf, 0, j_pf)
        self.assertFalse(j_pf["ok"])
        self.assertEqual(j_pf["error"], "pm_clear_failed")


if __name__ == "__main__":
    unittest.main(verbosity=2)
