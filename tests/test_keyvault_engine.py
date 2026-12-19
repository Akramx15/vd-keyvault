#!/usr/bin/env python3
"""Comprehensive end-to-end unit tests for VD-KeyVault KeyVault & OhMyKeymint engine.

Executes the real POSIX shell scripts (`common/vdkv-omk.sh` and `common/vdkv-keyvault.sh`)
against real SQLite databases and simulated Android 14-17 environments (OMK keymaster.db,
Hardware TEE persistent.sqlite, AccountManager CE/DE DBs, ABX dual-root settings_ssaid.xml,
Vector CLI, and KernelSU post-fs-data.d atomic apply script).
"""

from __future__ import annotations

import json
import os
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
OMK_SH = REPO_ROOT / "common" / "vdkv-omk.sh"
KV_SH = REPO_ROOT / "common" / "vdkv-keyvault.sh"

# Exact Android 17 OhMyKeymint keymaster.db schema (verified from live Galaxy S23 Ultra)
OMK_SCHEMA_SQL = """
CREATE TABLE version (
    id INTEGER PRIMARY KEY,
    version INTEGER
);
CREATE TABLE keyentry (
    id INTEGER UNIQUE,
    key_type INTEGER,
    domain INTEGER,
    namespace INTEGER,
    alias BLOB,
    state INTEGER,
    km_uuid BLOB
);
CREATE TABLE blobentry (
    id INTEGER PRIMARY KEY,
    subcomponent_type INTEGER,
    keyentryid INTEGER,
    blob BLOB,
    state INTEGER DEFAULT 0
);
CREATE TABLE blobmetadata (
    id INTEGER PRIMARY KEY,
    blobentryid INTEGER,
    tag INTEGER,
    data ANY,
    UNIQUE (blobentryid, tag)
);
CREATE TABLE keyparameter (
    keyentryid INTEGER,
    tag INTEGER,
    data ANY,
    security_level INTEGER
);
CREATE TABLE keymetadata (
    keyentryid INTEGER,
    tag INTEGER,
    data ANY,
    UNIQUE (keyentryid, tag)
);
CREATE TABLE grant (
    id INTEGER UNIQUE,
    grantee INTEGER,
    keyentryid INTEGER,
    access_vector INTEGER
);
"""

# Android 14-17 Hardware Keystore2 persistent.sqlite schema
SYS_KEYSTORE_SCHEMA_SQL = """
CREATE TABLE keyentry (
    id INTEGER UNIQUE,
    creation_date DATETIME,
    domain INTEGER,
    namespace INTEGER,
    alias TEXT,
    state INTEGER
);
CREATE TABLE blobentry (
    id INTEGER PRIMARY KEY,
    subcomponent_type INTEGER,
    keyentryid INTEGER,
    blob BLOB,
    sec_level INTEGER
);
CREATE TABLE blobmetadata (
    id INTEGER PRIMARY KEY,
    blobentryid INTEGER,
    tag INTEGER,
    data ANY,
    UNIQUE (blobentryid, tag)
);
"""

ACCOUNTS_CE_SCHEMA_SQL = """
CREATE TABLE accounts (
    _id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL,
    type TEXT NOT NULL,
    password TEXT,
    UNIQUE(name, type)
);
CREATE TABLE authtokens (
    _id INTEGER PRIMARY KEY AUTOINCREMENT,
    accounts_id INTEGER NOT NULL,
    type TEXT NOT NULL,
    authtoken TEXT,
    UNIQUE(accounts_id, type)
);
CREATE TABLE extras (
    _id INTEGER PRIMARY KEY AUTOINCREMENT,
    accounts_id INTEGER,
    key TEXT NOT NULL,
    value TEXT,
    UNIQUE(accounts_id, key)
);
"""

ACCOUNTS_DE_SCHEMA_SQL = """
CREATE TABLE accounts (
    _id INTEGER PRIMARY KEY,
    name TEXT NOT NULL,
    type TEXT NOT NULL,
    previous_name TEXT,
    last_password_entry_time_millis_epoch INTEGER DEFAULT 0,
    UNIQUE(name, type)
);
CREATE TABLE grants (
    accounts_id INTEGER NOT NULL,
    auth_token_type STRING NOT NULL,
    uid INTEGER NOT NULL,
    UNIQUE(accounts_id, auth_token_type, uid)
);
CREATE TABLE visibility (
    accounts_id INTEGER NOT NULL,
    _package TEXT NOT NULL,
    value INTEGER,
    PRIMARY KEY(accounts_id, _package)
);
"""

SAMPLE_INJECTOR_TOML = """# Portable Keystore scoped mode
version = 1

scoop = [
  "com.akram.pktest",
]

[main]
enabled = true
log_level = "warn"

[filter]
enabled = true
deny_packages = []
block_android_package = true
allow_unknown_package = false

[intercept]
get_security_level = true
get_key_entry = true
"""

UPSTREAM_GMS_INJECTOR_TOML = """version = 1

scoop = [
  "com.google.android.gsf",
  "com.google.android.gms",
  "com.android.vending",
]

[main]
enabled = true
"""


def find_posix_sh() -> str:
    candidates = [
        r"C:\Program Files\Git\bin\sh.exe",
        r"C:\Program Files\Git\usr\bin\sh.exe",
        shutil.which("sh") or "",
        "/bin/sh",
        "/usr/bin/sh",
    ]
    for cand in candidates:
        if cand and Path(cand).is_file():
            return cand
    raise RuntimeError("POSIX sh binary not found on this machine")


def find_sqlite3() -> str:
    found = shutil.which("sqlite3")
    if found:
        return found
    win_sdk = Path.home() / "AppData/Local/Android/Sdk/platform-tools/sqlite3.exe"
    if win_sdk.is_file():
        return str(win_sdk)
    raise RuntimeError("sqlite3 CLI binary not found on PATH")


SH_BIN = find_posix_sh()
SQLITE3_BIN = find_sqlite3()


def to_posix(p: Path) -> str:
    """Use forward slashes so both Windows sqlite3.exe and Git Bash sh.exe resolve identically."""
    return p.resolve().as_posix()


def write_lf(path: Path, text: str, executable: bool = False) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(text.replace("\r\n", "\n").encode("utf-8"))
    if executable:
        try:
            path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        except OSError:
            pass


class MockAndroidEnv:
    """Self-contained synthetic Android 17 filesystem + stub binaries for shell engine tests."""

    def __init__(self, root: Path) -> None:
        self.root = root
        self.omk_dir = root / "omk"
        self.omk_data = self.omk_dir / "data"
        self.omk_db = self.omk_data / "keymaster.db"
        self.omk_state = root / "omk_state"
        self.omk_mod = root / "omk_mod"
        self.proc_dir = root / "proc"
        self.boot_id_file = root / "boot_id"
        self.sys_ks_db = root / "sys_keystore" / "persistent.sqlite"
        self.ce_db = root / "system_ce" / "accounts_ce.db"
        self.de_db = root / "system_de" / "accounts_de.db"
        self.ssaid_file = root / "system_users" / "settings_ssaid.xml"
        self.pkgs_file = root / "system" / "packages.list"
        self.dumpsys_file = root / "dumpsys_account.txt"
        self.state_dir = root / "vdkv_state"
        self.staging_dir = self.state_dir / "staging"
        self.post_fs_dir = root / "post_fs_data_d"
        self.post_fs_script = self.post_fs_dir / "99-vdkv-apply.sh"
        self.tmp_dir = root / "tmp"
        self.backup_root = root / "backups"
        self.stub_bin = root / "stub_bin"
        self.vector_state = root / "vector_state"
        self.vector_cli = self.stub_bin / "vector_cli"
        self.abx2xml = self.stub_bin / "abx2xml"
        self.xml2abx = self.stub_bin / "xml2abx"

        for d in (
            self.omk_data,
            self.omk_state,
            self.omk_mod,
            self.proc_dir,
            self.sys_ks_db.parent,
            self.ce_db.parent,
            self.de_db.parent,
            self.ssaid_file.parent,
            self.pkgs_file.parent,
            self.state_dir,
            self.post_fs_dir,
            self.tmp_dir,
            self.backup_root,
            self.stub_bin,
            self.vector_state,
        ):
            d.mkdir(parents=True, exist_ok=True)

        self._install_stubs()

    def _install_stubs(self) -> None:
        # Mock Vector /data/adb/lspd/cli preserving scope list and module enabled state
        write_lf(self.vector_state / "enabled", "disabled\n")
        write_lf(self.vector_state / "scope.txt", "com.existing.other\n")
        write_lf(
            self.vector_cli,
            f"""#!/bin/sh
STATE="{to_posix(self.vector_state)}"
cmd="$1"; shift
case "$cmd" in
  modules)
    sub="$1"; shift
    case "$sub" in
      enable) echo "enabled" > "$STATE/enabled" ;;
      disable) echo "disabled" > "$STATE/enabled" ;;
      ls)
        st=$(cat "$STATE/enabled" 2>/dev/null || echo disabled)
        printf 'PACKAGE                     UID    STATUS\\n'
        printf '-------------------------------------------\\n'
        printf 'com.akram.portablekeystore  10355  %s\\n' "$st"
        ;;
    esac
    ;;
  scope)
    sub="$1"; mod="$2"; shift 2
    case "$sub" in
      ls)
        printf 'APP_PACKAGE         USER_ID\\n'
        printf '---------------------------\\n'
        while IFS= read -r p; do
          [ -n "$p" ] && printf '%-20s0\\n' "$p"
        done < "$STATE/scope.txt"
        ;;
      add)
        for item in "$@"; do
          p="${{item%/*}}"
          grep -Fx "$p" "$STATE/scope.txt" >/dev/null 2>&1 || printf '%s\\n' "$p" >> "$STATE/scope.txt"
        done
        ;;
      rm)
        for item in "$@"; do
          p="${{item%/*}}"
          grep -Fvx "$p" "$STATE/scope.txt" > "$STATE/scope.tmp" 2>/dev/null || true
          mv -f "$STATE/scope.tmp" "$STATE/scope.txt"
        done
        ;;
    esac
    ;;
esac
exit 0
""",
            executable=True,
        )

        # Mock abx2xml / xml2abx preserving authentic 4-byte magic b"ABX\x00"
        write_lf(
            self.abx2xml,
            """#!/bin/sh
# Strips 4-byte ABX\\0 header to yield UTF-8 XML
in="$1"; out="$2"
if [ "$out" = "-" ]; then
  dd if="$in" bs=1 skip=4 2>/dev/null
else
  dd if="$in" bs=1 skip=4 of="$out" 2>/dev/null
fi
""",
            executable=True,
        )
        write_lf(
            self.xml2abx,
            """#!/bin/sh
# Prepends 4-byte ABX\\0 header to UTF-8 XML
in="$1"; out="$2"
{ printf 'ABX\\000'; cat "$in"; } > "$out"
""",
            executable=True,
        )

    def write_abx_ssaid(self, xml_text: str) -> None:
        self.ssaid_file.write_bytes(b"ABX\x00" + xml_text.encode("utf-8"))

    def read_abx_ssaid(self, path: Path | None = None) -> tuple[bool, str]:
        raw = (path or self.ssaid_file).read_bytes()
        if raw.startswith(b"ABX\x00"):
            return True, raw[4:].decode("utf-8")
        return False, raw.decode("utf-8")

    def env(self) -> dict[str, str]:
        e = os.environ.copy()
        e.update(
            {
                "VDKV_MODDIR": to_posix(REPO_ROOT),
                "VDKV_SQLITE3": Path(SQLITE3_BIN).as_posix(),
                "VDKV_ABX2XML": to_posix(self.abx2xml),
                "VDKV_XML2ABX": to_posix(self.xml2abx),
                "VDKV_STATE_DIR": to_posix(self.state_dir),
                "VDKV_STAGING_DIR": to_posix(self.staging_dir),
                "VDKV_POST_FS_DIR": to_posix(self.post_fs_dir),
                "VDKV_POST_FS_SCRIPT": to_posix(self.post_fs_script),
                "VDKV_TMP_DIR": to_posix(self.tmp_dir),
                "VDKV_OMK_DIR": to_posix(self.omk_dir),
                "VDKV_OMK_DATA_DIR": to_posix(self.omk_data),
                "VDKV_OMK_KEYMASTER_DB": to_posix(self.omk_db),
                "VDKV_OMK_STATE_DIR": to_posix(self.omk_state),
                "VDKV_OMK_MOD_DIR": to_posix(self.omk_mod),
                "VDKV_PROC_DIR": to_posix(self.proc_dir),
                "VDKV_BOOT_ID_FILE": to_posix(self.boot_id_file),
                "VDKV_SYS_KEYSTORE_DB": to_posix(self.sys_ks_db),
                "VDKV_ACCOUNTS_CE_DB": to_posix(self.ce_db),
                "VDKV_ACCOUNTS_DE_DB": to_posix(self.de_db),
                "VDKV_SSAID_FILE": to_posix(self.ssaid_file),
                "VDKV_PACKAGES_LIST": to_posix(self.pkgs_file),
                "VDKV_DUMPSYS_ACCOUNT_FILE": to_posix(self.dumpsys_file),
                "VDKV_VECTOR_CLI": to_posix(self.vector_cli),
                "VDKV_DRY_OWNERSHIP": "1",
            }
        )
        return e

    def run_sh(self, script: Path, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [SH_BIN, to_posix(script), *args],
            env=self.env(),
            text=True,
            encoding="utf-8",
            capture_output=True,
            check=False,
        )

    def run_json(self, script: Path, *args: str) -> tuple[int, dict]:
        res = self.run_sh(script, *args)
        try:
            data = json.loads(res.stdout.strip())
        except json.JSONDecodeError as exc:
            raise AssertionError(
                f"Invalid JSON from {script.name} {args} (rc={res.returncode}):\n"
                f"STDOUT: {res.stdout!r}\nSTDERR: {res.stderr!r}"
            ) from exc
        return res.returncode, data


class TestKeyVaultEngine(unittest.TestCase):
    def test_01_lf_line_endings_and_shell_syntax(self) -> None:
        for sh_path in (OMK_SH, KV_SH):
            raw = sh_path.read_bytes()
            self.assertNotIn(b"\r", raw, f"{sh_path.name} contains CRLF bytes!")
            text = raw.decode("utf-8")
            non_comment = "\n".join(
                ln for ln in text.splitlines() if not ln.lstrip().startswith("#")
            )
            self.assertNotIn("ARGIND", non_comment, f"{sh_path.name} must not use GNU-only ARGIND")
            self.assertNotIn("pidof ", non_comment, f"{sh_path.name} must not call pidof (D-state hang)")
            res = subprocess.run([SH_BIN, "-n", to_posix(sh_path)], text=True, capture_output=True)
            self.assertEqual(res.returncode, 0, f"sh -n failed for {sh_path.name}: {res.stderr}")

    def test_02_strict_package_validation_and_path_traversal_guard(self) -> None:
        with tempfile.TemporaryDirectory(prefix="vdkv_val_") as td:
            env = MockAndroidEnv(Path(td))
            bad_pkgs = [
                "",
                "singleword",
                "com.foo.",
                ".com.foo",
                "1com.foo",
                "_com.foo",
                "com..foo",
                "com.foo'; DROP TABLE keyentry;--",
                "com.foo$(id)",
                "com.foo`id`",
                "../etc/passwd",
                "com.foo bar",
                "--evil",
            ]
            for bad in bad_pkgs:
                rc, j = env.run_json(OMK_SH, "add", bad)
                self.assertNotEqual(rc, 0, f"omk add accepted invalid pkg {bad!r}")
                self.assertFalse(j["ok"])

                rc, j = env.run_json(OMK_SH, "inspect", bad)
                self.assertNotEqual(rc, 0, f"omk inspect accepted invalid pkg {bad!r}")
                self.assertFalse(j["ok"])

                rc, j = env.run_json(KV_SH, "backup-app", bad, to_posix(env.backup_root / "s"))
                self.assertNotEqual(rc, 0, f"kv backup-app accepted invalid pkg {bad!r}")
                self.assertFalse(j["ok"])

            # Path traversal guard on backup_root / snap_dir
            rc, j = env.run_json(KV_SH, "backup-vault", to_posix(env.backup_root) + "/../escape")
            self.assertNotEqual(rc, 0)
            self.assertEqual(j["error"], "invalid_backup_root")

    def test_03_omk_injector_toml_add_remove_gms_guard_and_vector_sync(self) -> None:
        with tempfile.TemporaryDirectory(prefix="vdkv_omk_") as td:
            env = MockAndroidEnv(Path(td))
            write_lf(env.omk_dir / "injector.toml", SAMPLE_INJECTOR_TOML)
            write_lf(env.omk_dir / "config.toml", 'root_kek_seed = "seed_a"\n')
            write_lf(env.omk_mod / "module.prop", "id=ohmykeymint\nversion=v1.3.0\n")
            write_lf(env.pkgs_file, "com.akram.portablekeystore 10355 0 /data/user/0/com.akram.portablekeystore\n")

            # 1. GMS / GSF / Play Store MUST be blocked by default
            for protected in (
                "com.google.android.gms",
                "com.google.android.gsf",
                "com.android.vending",
            ):
                rc, j = env.run_json(OMK_SH, "add", protected)
                self.assertEqual(rc, 2)
                self.assertFalse(j["ok"])
                self.assertTrue(j["blocked"])
                self.assertEqual(j["error"], "protected_gms_package")
                self.assertIn("Evolution X", j["message_en"])
                self.assertIn("محظور", j["message_ar"])

            # Verify injector.toml untouched after blocked adds
            parsed = tomllib.loads((env.omk_dir / "injector.toml").read_text(encoding="utf-8"))
            self.assertEqual(parsed["scoop"], ["com.akram.pktest"])
            self.assertFalse((env.omk_state / "restart.injector").exists())

            # 2. Add normal app -> updates quoted TOML, preserves [main]/[filter]/[intercept],
            #    triggers restart.injector, and leaves Vector scope UNTOUCHED by default (v1.0.1 decoupling!).
            rc, j = env.run_json(OMK_SH, "add", "app.baly.passenger")
            self.assertEqual(rc, 0, j)
            self.assertTrue(j["ok"])
            self.assertEqual(j["scoop"], ["com.akram.pktest", "app.baly.passenger"])
            self.assertFalse(j["vector_synced"])
            self.assertFalse(j["in_vector_scope"])
            self.assertTrue(j["reloaded"])
            self.assertTrue((env.omk_state / "restart.injector").exists())

            # Validate generated TOML strictly with Python's tomllib
            toml_text = (env.omk_dir / "injector.toml").read_text(encoding="utf-8")
            self.assertIn('scoop = ["com.akram.pktest", "app.baly.passenger"]', toml_text)
            parsed = tomllib.loads(toml_text)
            self.assertEqual(parsed["version"], 1)
            self.assertEqual(parsed["scoop"], ["com.akram.pktest", "app.baly.passenger"])
            self.assertTrue(parsed["main"]["enabled"])
            self.assertTrue(parsed["filter"]["block_android_package"])
            self.assertTrue(parsed["intercept"]["get_key_entry"])

            # Verify Vector module stayed disabled & pre-existing scope untouched!
            self.assertEqual((env.vector_state / "enabled").read_text().strip(), "disabled")
            scope_items = (env.vector_state / "scope.txt").read_text().splitlines()
            self.assertIn("com.existing.other", scope_items)
            self.assertNotIn("app.baly.passenger", scope_items)

            # 2b. Explicit --with-vector (or independent vector-add) enables Vector & preserves existing apps!
            rc, jv = env.run_json(OMK_SH, "add", "app.baly.passenger", "--with-vector")
            self.assertEqual(rc, 0, jv)
            self.assertTrue(jv["vector_synced"])
            self.assertTrue(jv["in_vector_scope"])
            self.assertEqual((env.vector_state / "enabled").read_text().strip(), "enabled")
            scope_items = (env.vector_state / "scope.txt").read_text().splitlines()
            self.assertIn("com.existing.other", scope_items)
            self.assertIn("app.baly.passenger", scope_items)

            # 3. Override with --force-unsafe -> omk status flags gms_shield_safe=False
            rc, j = env.run_json(OMK_SH, "add", "com.google.android.gms", "--force-unsafe")
            self.assertEqual(rc, 0)
            rc, st = env.run_json(OMK_SH, "status")
            self.assertEqual(rc, 0)
            self.assertFalse(st["gms_shield_safe"])
            self.assertEqual(st["gms_shield_violations"], ["com.google.android.gms"])
            self.assertEqual(st["omk_version"], "v1.3.0")
            self.assertTrue(st["vector_module_enabled"])

            # 4. Remove GMS & app.baly.passenger (--with-vector) -> preserves com.akram.pktest and com.existing.other
            (env.omk_state / "restart.injector").unlink()
            rc, j = env.run_json(OMK_SH, "remove", "com.google.android.gms")
            self.assertEqual(rc, 0)
            rc, j = env.run_json(OMK_SH, "remove", "app.baly.passenger", "--with-vector")
            self.assertEqual(rc, 0)
            self.assertTrue(j["was_present"])
            self.assertTrue(j["vector_synced"])
            self.assertFalse(j["in_vector_scope"])
            self.assertTrue(j["reloaded"])
            self.assertEqual(j["scoop"], ["com.akram.pktest"])
            self.assertTrue((env.omk_state / "restart.injector").exists())

            parsed = tomllib.loads((env.omk_dir / "injector.toml").read_text(encoding="utf-8"))
            self.assertEqual(parsed["scoop"], ["com.akram.pktest"])
            scope_items = (env.vector_state / "scope.txt").read_text().splitlines()
            self.assertIn("com.existing.other", scope_items)
            self.assertNotIn("app.baly.passenger", scope_items)

            rc, st = env.run_json(OMK_SH, "status")
            self.assertTrue(st["gms_shield_safe"])
            self.assertEqual(st["gms_shield_violations"], [])

    def test_04_omk_inspect_and_batch_readiness(self) -> None:
        with tempfile.TemporaryDirectory(prefix="vdkv_insp_") as td:
            env = MockAndroidEnv(Path(td))
            write_lf(
                env.omk_dir / "injector.toml",
                'version = 1\nscoop = ["app.baly.passenger", "com.bank.legacy", "com.super.locked"]\n',
            )
            write_lf(env.vector_state / "scope.txt", "app.baly.passenger\n")
            write_lf(
                env.pkgs_file,
                "\n".join(
                    [
                        "app.baly.passenger 10480 0 /data/user/0/app.baly.passenger",
                        "com.bank.legacy 10481 0 /data/user/0/com.bank.legacy",
                        "com.super.locked 10482 0 /data/user/0/com.super.locked",
                        "com.fresh.app 10483 0 /data/user/0/com.fresh.app",
                    ]
                )
                + "\n",
            )
            env.write_abx_ssaid(
                "<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>\n"
                '<settings version="-1">\n'
                '  <setting id="2" name="10480" value="aabbccdd11223344" package="app.baly.passenger" defaultValue="aabbccdd11223344" defaultSysSet="false" tag="null" />\n'
                "</settings>\n"
                "<namespaceHashes />\n"
            )

            # Seed OMK keymaster.db
            c = sqlite3.connect(str(env.omk_db))
            c.executescript(OMK_SCHEMA_SQL)
            # app.baly.passenger: 2 portable keys (AES-256 + EC-256)
            c.execute(
                "INSERT INTO keyentry VALUES (101, 0, 0, 10480, ?, 1, ?)",
                (b"_androidx_security_master_key_", b"\x11" * 16),
            )
            c.execute("INSERT INTO blobentry VALUES (1, 1, 101, ?, 1)", (b"\xde\xad",))
            c.execute("INSERT INTO blobmetadata (blobentryid, tag, data) VALUES (1, 4, ?)", (b"\xaa" * 16,))
            c.execute("INSERT INTO keyparameter VALUES (101, 268435458, 32, 1)")   # AES
            c.execute("INSERT INTO keyparameter VALUES (101, 805306371, 256, 1)")  # 256-bit

            c.execute(
                "INSERT INTO keyentry VALUES (102, 0, 0, 10480, ?, 1, ?)",
                (b"signing_ec_key", b"\x11" * 16),
            )
            c.execute("INSERT INTO blobentry VALUES (2, 1, 102, ?, 1)", (b"\xbe\xef",))
            c.execute("INSERT INTO keyparameter VALUES (102, 268435458, 3, 1)")    # EC
            c.execute("INSERT INTO keyparameter VALUES (102, 805306371, 256, 1)")  # 256-bit

            # com.super.locked: 1 super-encrypted key (tag=0, data=1)
            c.execute(
                "INSERT INTO keyentry VALUES (201, 0, 0, 10482, ?, 1, ?)",
                (b"lskf_key", b"\x22" * 16),
            )
            c.execute("INSERT INTO blobentry VALUES (3, 1, 201, ?, 1)", (b"\x99",))
            c.execute("INSERT INTO blobmetadata (blobentryid, tag, data) VALUES (3, 0, 1)")
            c.execute("INSERT INTO keyparameter VALUES (201, 268435458, 1, 1)")     # RSA
            c.execute("INSERT INTO keyparameter VALUES (201, 805306371, 2048, 1)")  # 2048-bit
            c.commit()
            c.close()

            # Seed Hardware persistent.sqlite (com.bank.legacy still has a HW TEE key!)
            s = sqlite3.connect(str(env.sys_ks_db))
            s.executescript(SYS_KEYSTORE_SCHEMA_SQL)
            s.execute("INSERT INTO keyentry VALUES (50, '2026-12-12', 0, 10481, 'hw_bank_key', 1)")
            s.commit()
            s.close()

            # Seed AccountManager CE DB
            ac = sqlite3.connect(str(env.ce_db))
            ac.executescript(ACCOUNTS_CE_SCHEMA_SQL)
            ac.execute("INSERT INTO accounts VALUES (1, '+9647700000', 'app.baly.passenger', 'pw')")
            ac.commit()
            ac.close()

            # 1. Inspect ready app
            rc, j = env.run_json(OMK_SH, "inspect", "app.baly.passenger")
            self.assertEqual(rc, 0, j)
            self.assertEqual(j["readiness"], "ready")
            self.assertTrue(j["in_omk"])
            self.assertTrue(j["in_vector_scope"])
            self.assertEqual(j["omk_key_count"], 2)
            self.assertEqual(j["omk_super_encrypted_count"], 0)
            self.assertEqual(j["hw_key_count"], 0)
            self.assertEqual(j["account_count"], 1)
            self.assertEqual(j["ssaid"], "aabbccdd11223344")
            self.assertEqual(j["omk_keys"][0]["alias"], "_androidx_security_master_key_")
            self.assertEqual(j["omk_keys"][0]["algorithm"], "AES")
            self.assertEqual(j["omk_keys"][0]["key_size"], 256)
            self.assertEqual(j["omk_keys"][1]["algorithm"], "EC")
            self.assertTrue(j["advice_en"] and j["advice_ar"])

            # 2. Inspect HW-key app -> needs_regen
            rc, j = env.run_json(OMK_SH, "inspect", "com.bank.legacy")
            self.assertEqual(rc, 0)
            self.assertEqual(j["readiness"], "needs_regen")
            self.assertEqual(j["hw_key_count"], 1)

            # 3. Inspect super-encrypted app -> needs_regen
            rc, j = env.run_json(OMK_SH, "inspect", "com.super.locked")
            self.assertEqual(rc, 0)
            self.assertEqual(j["readiness"], "needs_regen")
            self.assertEqual(j["omk_super_encrypted_count"], 1)
            self.assertEqual(j["omk_keys"][0]["algorithm"], "RSA")
            self.assertEqual(j["omk_keys"][0]["key_size"], 2048)

            # 4. Inspect non-OMK app -> not_in_omk
            rc, j = env.run_json(OMK_SH, "inspect", "com.fresh.app")
            self.assertEqual(rc, 0)
            self.assertEqual(j["readiness"], "not_in_omk")

            # 5. Batch TSV & Batch JSON
            res = env.run_sh(OMK_SH, "batch-tsv")
            self.assertEqual(res.returncode, 0, res.stderr)
            lines = {ln.split("\t")[0]: ln.split("\t") for ln in res.stdout.strip().splitlines()}
            self.assertEqual(lines["app.baly.passenger"], ["app.baly.passenger", "1", "2", "0", "1", "1", "ready"])
            self.assertEqual(lines["com.bank.legacy"], ["com.bank.legacy", "1", "0", "1", "0", "0", "needs_regen"])
            self.assertEqual(lines["com.super.locked"], ["com.super.locked", "1", "1", "0", "0", "0", "needs_regen"])
            self.assertEqual(lines["com.fresh.app"], ["com.fresh.app", "0", "0", "0", "0", "0", "not_in_omk"])

            rc, bj = env.run_json(OMK_SH, "batch-status")
            self.assertEqual(rc, 0)
            self.assertEqual(bj["apps"]["app.baly.passenger"]["readiness"], "ready")
            self.assertEqual(bj["apps"]["com.bank.legacy"]["hw_keys"], 1)

    def test_05_keystore_export_same_rom_merge_and_cross_format_boot_level_key_fix(self) -> None:
        with tempfile.TemporaryDirectory(prefix="vdkv_ks_") as td:
            env = MockAndroidEnv(Path(td))
            write_lf(env.omk_dir / "config.toml", 'root_kek_seed = "OLD_ROM_SEED_111"\nkak_seed = "OLD_KAK"\n')
            write_lf(env.omk_dir / "injector.toml", 'version = 1\nscoop = ["app.baly.passenger"]\n')
            write_lf(env.omk_dir / "keybox.xml", "<AndroidAttestation></AndroidAttestation>\n")
            (env.omk_data / "keymint.dat").write_bytes(b"OLD_KEYMINT_DAT_BYTES")
            write_lf(env.pkgs_file, "app.baly.passenger 10480 0 /data/user/0/app.baly.passenger\n")

            # Seed OLD ROM OMK keymaster.db with system keys + app keys + unrelated app keys
            c = sqlite3.connect(str(env.omk_db))
            c.executescript(OMK_SCHEMA_SQL)
            c.execute("INSERT INTO version VALUES (1, 1)")
            # System keys (namespace < 10000)
            c.execute("INSERT INTO keyentry VALUES (1, 0, 0, 1017, ?, 1, ?)", (b"boot_level_key", b"\x01" * 16))
            c.execute("INSERT INTO blobentry VALUES (1, 1, 1, ?, 1)", (b"OLD_BOOT_LEVEL_BLOB",))
            c.execute("INSERT INTO blobmetadata (id, blobentryid, tag, data) VALUES (1, 1, 4, ?)", (b"\x01" * 16,))
            c.execute("INSERT INTO keyentry VALUES (2, 0, 0, 0, ?, 1, ?)", (b"USER_SUPER_KEY", b"\x01" * 16))
            c.execute("INSERT INTO blobentry VALUES (2, 1, 2, ?, 1)", (b"OLD_SUPER_KEY_BLOB",))
            # Target app (UID 10480): 2 keys with binary blobs, blobmetadata, keyparameter, keymetadata
            c.execute("INSERT INTO keyentry VALUES (10, 0, 0, 10480, ?, 1, ?)", (b"master_aes", b"\xaa" * 16))
            c.execute("INSERT INTO blobentry VALUES (50, 1, 10, ?, 1)", (b"\xde\xad\xbe\xef\x00\x01",))
            c.execute("INSERT INTO blobmetadata (id, blobentryid, tag, data) VALUES (10, 50, 4, ?)", (b"\xaa" * 16,))
            c.execute("INSERT INTO keyparameter VALUES (10, 268435458, 32, 1)")
            c.execute("INSERT INTO keyparameter VALUES (10, 805306371, 256, 1)")
            c.execute("INSERT INTO keymetadata VALUES (10, 0, 1700000000)")
            c.execute("INSERT INTO keyentry VALUES (11, 0, 0, 10480, ?, 1, ?)", (b"session_hmac", b"\xaa" * 16))
            c.execute("INSERT INTO blobentry VALUES (51, 1, 11, ?, 1)", (b"\xca\xfe\xba\xbe",))
            c.execute("INSERT INTO blobmetadata (id, blobentryid, tag, data) VALUES (11, 51, 4, ?)", (b"\xbb" * 16,))
            # Unrelated app (UID 10499)
            c.execute("INSERT INTO keyentry VALUES (12, 0, 0, 10499, ?, 1, ?)", (b"other_app_key", b"\xcc" * 16))
            c.execute("INSERT INTO blobentry VALUES (52, 1, 12, ?, 1)", (b"\x55\x66",))
            c.commit()
            c.close()

            snap_dir = env.backup_root / "app.baly.passenger" / "2026-12-13_01-00-00"
            rc, bj = env.run_json(
                KV_SH, "backup-keystore", "app.baly.passenger", to_posix(snap_dir), to_posix(env.backup_root)
            )
            self.assertEqual(rc, 0, bj)
            self.assertTrue(bj["ok"])
            self.assertEqual(bj["keystore_entries"], 2)
            self.assertEqual(bj["blob_entries"], 2)
            self.assertTrue(bj["vault_updated"])

            # Verify _omk_vault/omk_system_keys.sqlite contains ONLY system keys (<10000)
            vault_sys_db = env.backup_root / "_omk_vault" / "omk_system_keys.sqlite"
            self.assertTrue(vault_sys_db.is_file())
            vc = sqlite3.connect(str(vault_sys_db))
            sys_ns = vc.execute("SELECT namespace, CAST(alias AS TEXT) FROM keyentry ORDER BY id").fetchall()
            self.assertEqual(sys_ns, [(1017, "boot_level_key"), (0, "USER_SUPER_KEY")])
            vc.close()

            # Verify per-app export contains ONLY app.baly.passenger keys
            ks_exp = snap_dir / "keystore_rows.sqlite"
            ec = sqlite3.connect(str(ks_exp))
            exp_rows = ec.execute("SELECT namespace, CAST(alias AS TEXT) FROM keyentry ORDER BY id").fetchall()
            self.assertEqual(exp_rows, [(10480, "master_aes"), (10480, "session_hmac")])
            ec.close()

            # --- Part A: Same-ROM restore (new UID 10555, colliding keyentry.id & blobmetadata.id) ---
            write_lf(env.pkgs_file, "app.baly.passenger 10555 0 /data/user/0/app.baly.passenger\n")
            c2 = sqlite3.connect(str(env.omk_db))
            try:
                c2.execute("DELETE FROM blobmetadata WHERE blobentryid IN (SELECT id FROM blobentry WHERE keyentryid IN (SELECT id FROM keyentry WHERE namespace = 10480))")
                c2.execute("DELETE FROM blobentry WHERE keyentryid IN (SELECT id FROM keyentry WHERE namespace = 10480)")
                c2.execute("DELETE FROM keyparameter WHERE keyentryid IN (SELECT id FROM keyentry WHERE namespace = 10480)")
                c2.execute("DELETE FROM keymetadata WHERE keyentryid IN (SELECT id FROM keyentry WHERE namespace = 10480)")
                c2.execute("DELETE FROM keyentry WHERE namespace = 10480")
                # Insert a colliding system key using old id=10 AND a stale app key for UID 10555 + colliding blobmetadata id=10
                c2.execute("INSERT INTO keyentry VALUES (10, 0, 2, 100, ?, 1, ?)", (b"system_guard", b"\x99" * 16))
                c2.execute("INSERT INTO keyentry VALUES (99, 0, 0, 10555, ?, 1, ?)", (b"master_aes", b"\x99" * 16))
                c2.execute("INSERT INTO blobentry VALUES (99, 1, 99, ?, 1)", (b"\x00\x00",))
                c2.execute("INSERT INTO blobmetadata (id, blobentryid, tag, data) VALUES (10, 99, 4, ?)", (b"\x00" * 16,))
                # Also occupy blobmetadata id=11 on unrelated app key so auto-increment must allocate fresh IDs!
                c2.execute("INSERT INTO blobmetadata (id, blobentryid, tag, data) VALUES (11, 52, 4, ?)", (b"\xcc" * 16,))
                c2.commit()
            finally:
                c2.close()

            rc, rj = env.run_json(
                KV_SH, "restore-keystore", "app.baly.passenger", to_posix(snap_dir), to_posix(env.backup_root)
            )
            self.assertEqual(rc, 0, rj)
            self.assertFalse(rj["cross_format"])
            self.assertEqual(rj["keystore_merged"], 2)
            self.assertEqual(rj["blobs_merged"], 2)
            self.assertTrue(rj["needs_reboot"])

            sc = sqlite3.connect(str(env.staging_dir / "keymaster.db"))
            self.assertEqual(sc.execute("PRAGMA integrity_check").fetchone()[0], "ok")
            # System key with id=10 and unrelated app UID 10499 untouched
            self.assertEqual(
                sc.execute("SELECT CAST(alias AS TEXT) FROM keyentry WHERE id = 10").fetchone()[0],
                "system_guard",
            )
            self.assertEqual(
                sc.execute("SELECT COUNT(*) FROM keyentry WHERE namespace = 10499").fetchone()[0], 1
            )
            # App keys remapped to UID 10555 with 62-bit positive random IDs & exact binary blobs
            app_rows = sc.execute(
                "SELECT id, CAST(alias AS TEXT) FROM keyentry WHERE domain = 0 AND namespace = 10555 ORDER BY CAST(alias AS TEXT)"
            ).fetchall()
            self.assertEqual(len(app_rows), 2)
            by_alias = {alias: kid for kid, alias in app_rows}
            for kid in by_alias.values():
                self.assertGreaterEqual(kid, 1)
                self.assertLessEqual(kid, (1 << 62))
                self.assertNotIn(kid, (10, 11, 99))
            b_master = sc.execute(
                "SELECT blob FROM blobentry WHERE keyentryid = ?", (by_alias["master_aes"],)
            ).fetchone()[0]
            self.assertEqual(b_master, b"\xde\xad\xbe\xef\x00\x01")
            b_hmac = sc.execute(
                "SELECT blob FROM blobentry WHERE keyentryid = ?", (by_alias["session_hmac"],)
            ).fetchone()[0]
            self.assertEqual(b_hmac, b"\xca\xfe\xba\xbe")
            # keyparameter & keymetadata remapped to new keyentryid
            kp = sc.execute(
                "SELECT tag, data FROM keyparameter WHERE keyentryid = ? ORDER BY tag",
                (by_alias["master_aes"],),
            ).fetchall()
            self.assertEqual(kp, [(268435458, 32), (805306371, 256)])
            km = sc.execute(
                "SELECT data FROM keymetadata WHERE keyentryid = ?", (by_alias["master_aes"],)
            ).fetchone()[0]
            self.assertEqual(km, 1700000000)
            sc.close()

            # --- Part B: FULL FORMAT DATA simulation (Cross-Format boot_level_key Fix!) ---
            env.run_json(KV_SH, "clear-staging")
            write_lf(env.omk_dir / "config.toml", 'root_kek_seed = "NEW_ROM_SEED_999"\nkak_seed = "NEW_KAK"\n')
            write_lf(env.omk_dir / "injector.toml", UPSTREAM_GMS_INJECTOR_TOML)
            (env.omk_data / "keymint.dat").write_bytes(b"NEW_ROM_KEYMINT_DAT")
            write_lf(env.omk_dir / "crash_count", "3\n")
            env.omk_db.unlink()
            # Fresh ROM keymaster.db has a boot_level_key encrypted with NEW_ROM_SEED_999 (would crash OMK!)
            cf = sqlite3.connect(str(env.omk_db))
            cf.executescript(OMK_SCHEMA_SQL)
            cf.execute("INSERT INTO keyentry VALUES (1, 0, 0, 1017, ?, 1, ?)", (b"boot_level_key", b"\xff" * 16))
            cf.execute("INSERT INTO blobentry VALUES (1, 1, 1, ?, 1)", (b"NEW_ROM_WRONG_SEED_BLOB",))
            cf.commit()
            cf.close()

            write_lf(env.pkgs_file, "app.baly.passenger 10612 0 /data/user/0/app.baly.passenger\n")
            rc, rj2 = env.run_json(
                KV_SH, "restore-keystore", "app.baly.passenger", to_posix(snap_dir), to_posix(env.backup_root)
            )
            self.assertEqual(rc, 0, rj2)
            self.assertTrue(rj2["cross_format"], "Failed to detect cross-format config.toml mismatch!")
            self.assertEqual(rj2["keystore_merged"], 2)
            self.assertTrue(rj2["needs_reboot"])

            # Verify live config.toml + keymint.dat restored from vault, crash_count cleared, GMS gone!
            self.assertIn("OLD_ROM_SEED_111", (env.omk_dir / "config.toml").read_text(encoding="utf-8"))
            self.assertEqual((env.omk_data / "keymint.dat").read_bytes(), b"OLD_KEYMINT_DAT_BYTES")
            self.assertFalse((env.omk_dir / "crash_count").exists())
            parsed_inj = tomllib.loads((env.omk_dir / "injector.toml").read_text(encoding="utf-8"))
            self.assertEqual(parsed_inj["scoop"], ["app.baly.passenger"])

            # Verify staged keymaster.db boot_level_key came from OLD VAULT, NOT NEW_ROM_WRONG_SEED_BLOB!
            sc2 = sqlite3.connect(str(env.staging_dir / "keymaster.db"))
            self.assertEqual(sc2.execute("PRAGMA integrity_check").fetchone()[0], "ok")
            boot_blob = sc2.execute(
                "SELECT b.blob FROM blobentry b JOIN keyentry k ON b.keyentryid = k.id "
                "WHERE k.namespace = 1017 AND CAST(k.alias AS TEXT) = 'boot_level_key'"
            ).fetchone()[0]
            self.assertEqual(boot_blob, b"OLD_BOOT_LEVEL_BLOB")
            super_blob = sc2.execute(
                "SELECT b.blob FROM blobentry b JOIN keyentry k ON b.keyentryid = k.id "
                "WHERE k.namespace = 0 AND CAST(k.alias AS TEXT) = 'USER_SUPER_KEY'"
            ).fetchone()[0]
            self.assertEqual(super_blob, b"OLD_SUPER_KEY_BLOB")
            restored_app_cnt = sc2.execute(
                "SELECT COUNT(*) FROM keyentry WHERE domain = 0 AND namespace = 10612"
            ).fetchone()[0]
            self.assertEqual(restored_app_cnt, 2)
            sc2.close()

    def test_06_account_manager_backup_and_aligned_ce_de_restore(self) -> None:
        with tempfile.TemporaryDirectory(prefix="vdkv_acct_") as td:
            env = MockAndroidEnv(Path(td))
            write_lf(env.pkgs_file, "app.baly.passenger 10480 0 /data/user/0/app.baly.passenger\n")
            write_lf(
                env.dumpsys_file,
                "RegisteredServicesCache: 2 services\n"
                "  ServiceInfo: AuthenticatorDescription {type=app.baly.auth}, "
                "ComponentInfo{app.baly.passenger/app.baly.passenger.AuthService}, uid 10480\n"
                "  ServiceInfo: AuthenticatorDescription {type=com.google}, "
                "ComponentInfo{com.google.android.gms/com.google.Auth}, uid 10123\n",
            )

            # Seed OLD accounts_ce.db & accounts_de.db
            c = sqlite3.connect(str(env.ce_db))
            c.executescript(ACCOUNTS_CE_SCHEMA_SQL)
            c.execute("INSERT INTO accounts VALUES (2, 'g@gmail.com', 'com.google', NULL)")
            c.execute("INSERT INTO accounts VALUES (3, 'user1', 'app.baly.passenger', 'pw_main')")
            c.execute("INSERT INTO accounts VALUES (4, 'oauth_u', 'app.baly.auth', 'pw''quote')")
            c.execute("INSERT INTO authtokens VALUES (1, 3, 'bearer', '{\"tok\":\"o''brien\"}')")
            c.execute("INSERT INTO authtokens VALUES (2, 4, 'refresh', 'ref_tok_2')")
            c.execute("INSERT INTO extras VALUES (1, 3, 'device_id', 'dev-123')")
            c.commit()
            c.close()

            d = sqlite3.connect(str(env.de_db))
            d.executescript(ACCOUNTS_DE_SCHEMA_SQL)
            d.execute("INSERT INTO accounts VALUES (2, 'g@gmail.com', 'com.google', NULL, 0)")
            d.execute("INSERT INTO accounts VALUES (3, 'user1', 'app.baly.passenger', 'old_u1', 1234567)")
            d.execute("INSERT INTO accounts VALUES (4, 'oauth_u', 'app.baly.auth', NULL, 9876543)")
            d.execute("INSERT INTO grants VALUES (3, 'bearer', 10480)")
            d.execute("INSERT INTO grants VALUES (3, 'shared', 10999)")
            d.execute("INSERT INTO visibility VALUES (3, 'app.baly.passenger', 1)")
            d.execute("INSERT INTO visibility VALUES (4, 'app.baly.passenger', 2)")
            d.commit()
            d.close()

            snap_dir = env.backup_root / "app.baly.passenger" / "snap1"
            rc, bj = env.run_json(KV_SH, "backup-accounts", "app.baly.passenger", to_posix(snap_dir))
            self.assertEqual(rc, 0, bj)
            self.assertEqual(bj["account_entries"], 2)
            self.assertEqual(set(bj["account_types"]), {"app.baly.passenger", "app.baly.auth"})
            self.assertTrue((snap_dir / "accounts.sql").is_file())

            # Fresh ROM accounts_ce.db (max _id=7) and accounts_de.db (max _id=9) + stale colliding user1
            env.ce_db.unlink()
            env.de_db.unlink()
            c2 = sqlite3.connect(str(env.ce_db))
            c2.executescript(ACCOUNTS_CE_SCHEMA_SQL)
            c2.execute("INSERT INTO accounts VALUES (7, 'fresh@gmail.com', 'com.google', NULL)")
            c2.execute("INSERT INTO accounts VALUES (5, 'user1', 'app.baly.passenger', 'stale_pw')")
            c2.execute("INSERT INTO authtokens VALUES (1, 5, 'bearer', 'stale_tok')")
            c2.commit()
            c2.close()

            d2 = sqlite3.connect(str(env.de_db))
            d2.executescript(ACCOUNTS_DE_SCHEMA_SQL)
            d2.execute("INSERT INTO accounts VALUES (9, 'fresh@gmail.com', 'com.google', NULL, 0)")
            d2.execute("INSERT INTO accounts VALUES (5, 'user1', 'app.baly.passenger', NULL, 0)")
            d2.commit()
            d2.close()

            write_lf(env.pkgs_file, "app.baly.passenger 10601 0 /data/user/0/app.baly.passenger\n")
            rc, rj = env.run_json(KV_SH, "restore-accounts", "app.baly.passenger", to_posix(snap_dir))
            self.assertEqual(rc, 0, rj)
            self.assertEqual(rj["accounts_merged"], 2)
            self.assertEqual(rj["old_uid"], 10480)
            self.assertEqual(rj["new_uid"], 10601)
            self.assertTrue(rj["needs_reboot"])

            # Verify live accounts_ce.db AND staged accounts_de.db have IDENTICAL _id (10 & 11)
            ce_out = sqlite3.connect(str(env.ce_db))
            de_out = sqlite3.connect(str(env.staging_dir / "accounts_de.db"))
            self.assertEqual(ce_out.execute("PRAGMA integrity_check").fetchone()[0], "ok")
            self.assertEqual(de_out.execute("PRAGMA integrity_check").fetchone()[0], "ok")

            ce_rows = ce_out.execute(
                "SELECT _id, name, type, password FROM accounts WHERE type != 'com.google' ORDER BY _id"
            ).fetchall()
            de_rows = de_out.execute(
                "SELECT _id, name, type, previous_name, last_password_entry_time_millis_epoch "
                "FROM accounts WHERE type != 'com.google' ORDER BY _id"
            ).fetchall()
            self.assertEqual(len(ce_rows), 2)
            self.assertEqual([(r[0], r[1], r[2]) for r in ce_rows], [(r[0], r[1], r[2]) for r in de_rows])
            self.assertEqual(ce_rows[0][0], 10)
            self.assertEqual(ce_rows[1][0], 11)
            self.assertEqual(ce_rows[1][3], "pw'quote")
            self.assertEqual(de_rows[0][3], "old_u1")
            self.assertEqual(de_rows[0][4], 1234567)

            # Verify authtokens (with single quote!), extras, remapped grants.uid, visibility, sqlite_sequence
            tok = ce_out.execute("SELECT authtoken FROM authtokens WHERE accounts_id = 10").fetchone()[0]
            self.assertEqual(tok, '{"tok":"o\'brien"}')
            ext = ce_out.execute("SELECT value FROM extras WHERE accounts_id = 10 AND key = 'device_id'").fetchone()[0]
            self.assertEqual(ext, "dev-123")
            grants = dict(
                de_out.execute("SELECT auth_token_type, uid FROM grants WHERE accounts_id = 10").fetchall()
            )
            self.assertEqual(grants, {"bearer": 10601, "shared": 10999})
            vis = de_out.execute("SELECT _package, value FROM visibility WHERE accounts_id = 10").fetchone()
            self.assertEqual(vis, ("app.baly.passenger", 1))
            seq = ce_out.execute("SELECT seq FROM sqlite_sequence WHERE name = 'accounts'").fetchone()[0]
            self.assertGreaterEqual(seq, 11)
            # Unrelated com.google account intact
            self.assertEqual(ce_out.execute("SELECT COUNT(*) FROM accounts WHERE type = 'com.google'").fetchone()[0], 1)
            ce_out.close()
            de_out.close()

    def test_07_ssaid_abx_dual_root_preservation_multiline_and_minified(self) -> None:
        for mode, sample_xml in (
            (
                "multiline",
                "<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>\n"
                '<settings version="-1">\n'
                '  <setting id="1" name="userkey" value="AAA" package="android" defaultValue="AAA" defaultSysSet="false" tag="null" />\n'
                '  <setting id="5" name="10480" value="1111222233334444" package="app.baly.passenger" defaultValue="1111222233334444" defaultSysSet="false" tag="null" />\n'
                "</settings>\n"
                "<namespaceHashes />\n",
            ),
            (
                "minified_single_line",
                "<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>"
                '<settings version="-1">'
                '<setting id="1" name="userkey" value="AAA" package="android" defaultValue="AAA" defaultSysSet="false" tag="null" />'
                '<setting id="5" name="10480" value="1111222233334444" package="app.baly.passenger" defaultValue="1111222233334444" defaultSysSet="false" tag="null" />'
                "</settings><namespaceHashes />",
            ),
        ):
            with self.subTest(xml_mode=mode), tempfile.TemporaryDirectory(prefix="vdkv_ssaid_") as td:
                env = MockAndroidEnv(Path(td))
                write_lf(
                    env.pkgs_file,
                    "app.baly.passenger 10480 0 /data/user/0/app.baly.passenger\n"
                    "iq.gov.ur.urauth 10485 0 /data/user/0/iq.gov.ur.urauth\n",
                )
                env.write_abx_ssaid(sample_xml)

                snap1 = env.backup_root / "app.baly.passenger" / "s1"
                rc, bj = env.run_json(KV_SH, "backup-ssaid", "app.baly.passenger", to_posix(snap1))
                self.assertEqual(rc, 0, bj)
                self.assertEqual(bj["ssaid"], "1111222233334444")
                self.assertTrue(bj["was_abx"])

                # Fresh ROM: app.baly.passenger gets new UID 10700 & new SSAID; iq.gov.ur.urauth missing from XML!
                fresh_xml = (
                    "<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>\n"
                    '<settings version="-1">\n'
                    '  <setting id="1" name="userkey" value="BBB" package="android" defaultValue="BBB" defaultSysSet="false" tag="null" />\n'
                    '  <setting id="8" name="10700" value="9999888877776666" package="app.baly.passenger" defaultValue="9999888877776666" defaultSysSet="false" tag="null" />\n'
                    "</settings>\n"
                    "<namespaceHashes />\n"
                )
                env.write_abx_ssaid(fresh_xml)
                write_lf(
                    env.pkgs_file,
                    "app.baly.passenger 10700 0 /data/user/0/app.baly.passenger\n"
                    "iq.gov.ur.urauth 10705 0 /data/user/0/iq.gov.ur.urauth\n",
                )

                # Snapshot for second app not yet present in fresh_xml
                snap2 = env.backup_root / "iq.gov.ur.urauth" / "s1"
                write_lf(
                    snap2 / "ssaid.json",
                    json.dumps({"package": "iq.gov.ur.urauth", "old_uid": 10485, "ssaid": "deadbeefcafebabe", "was_abx": True}),
                )

                rc1, rj1 = env.run_json(KV_SH, "restore-ssaid", "app.baly.passenger", to_posix(snap1))
                self.assertEqual(rc1, 0, rj1)
                self.assertTrue(rj1["ssaid_updated"])
                self.assertTrue(rj1["was_abx"])

                # Second restore accumulates on top of first staged SSAID XML
                rc2, rj2 = env.run_json(KV_SH, "restore-ssaid", "iq.gov.ur.urauth", to_posix(snap2))
                self.assertEqual(rc2, 0, rj2)
                self.assertTrue(rj2["ssaid_updated"])

                is_abx, staged_xml = env.read_abx_ssaid(env.staging_dir / "settings_ssaid.xml")
                self.assertTrue(is_abx, "Staged settings_ssaid.xml must be re-encoded as ABX!")
                # Dual-root <namespaceHashes /> MUST survive untouched AFTER </settings>
                self.assertIn("</settings>", staged_xml)
                after_settings = staged_xml.split("</settings>", 1)[1]
                self.assertIn("<namespaceHashes />", after_settings)
                # Both apps present with exact new UIDs & restored SSAIDs
                self.assertIn('name="10700" value="1111222233334444" package="app.baly.passenger" defaultValue="1111222233334444"', staged_xml)
                self.assertIn('id="9" name="10705" value="deadbeefcafebabe" package="iq.gov.ur.urauth" defaultValue="deadbeefcafebabe"', staged_xml)
                # Android system userkey untouched
                self.assertIn('name="userkey" value="BBB" package="android"', staged_xml)

    def test_08_full_multi_app_restore_and_atomic_post_fs_data_self_delete(self) -> None:
        with tempfile.TemporaryDirectory(prefix="vdkv_e2e_") as td:
            env = MockAndroidEnv(Path(td))
            write_lf(env.omk_dir / "config.toml", 'root_kek_seed = "SEED_V1"\n')
            write_lf(env.omk_dir / "injector.toml", 'version = 1\nscoop = ["app.baly.passenger", "iq.gov.ur.urauth"]\n')
            (env.omk_data / "keymint.dat").write_bytes(b"KM_DAT_V1")
            write_lf(
                env.pkgs_file,
                "app.baly.passenger 10480 0 /data/user/0/app.baly.passenger\n"
                "iq.gov.ur.urauth 10485 0 /data/user/0/iq.gov.ur.urauth\n",
            )
            env.write_abx_ssaid(
                "<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>\n"
                '<settings version="-1">\n'
                '  <setting id="1" name="10480" value="aaaa1111bbbb2222" package="app.baly.passenger" defaultValue="aaaa1111bbbb2222" defaultSysSet="false" tag="null" />\n'
                '  <setting id="2" name="10485" value="cccc3333dddd4444" package="iq.gov.ur.urauth" defaultValue="cccc3333dddd4444" defaultSysSet="false" tag="null" />\n'
                "</settings>\n<namespaceHashes />\n"
            )

            # Seed OMK DB + AccountManager DBs for BOTH apps
            c = sqlite3.connect(str(env.omk_db))
            c.executescript(OMK_SCHEMA_SQL)
            c.execute("INSERT INTO keyentry VALUES (1, 0, 0, 1017, ?, 1, ?)", (b"boot_level_key", b"\x01" * 16))
            c.execute("INSERT INTO blobentry VALUES (1, 1, 1, ?, 1)", (b"VAULT_BOOT_KEY",))
            c.execute("INSERT INTO keyentry VALUES (10, 0, 0, 10480, ?, 1, ?)", (b"baly_key", b"\x02" * 16))
            c.execute("INSERT INTO blobentry VALUES (2, 1, 10, ?, 1)", (b"BALY_SECRET_BLOB",))
            c.execute("INSERT INTO keyentry VALUES (20, 0, 0, 10485, ?, 1, ?)", (b"ur_key", b"\x03" * 16))
            c.execute("INSERT INTO blobentry VALUES (3, 1, 20, ?, 1)", (b"UR_SECRET_BLOB",))
            c.commit()
            c.close()

            ac = sqlite3.connect(str(env.ce_db))
            ac.executescript(ACCOUNTS_CE_SCHEMA_SQL)
            ac.execute("INSERT INTO accounts VALUES (1, 'baly_u', 'app.baly.passenger', 'p1')")
            ac.execute("INSERT INTO accounts VALUES (2, 'ur_u', 'iq.gov.ur.urauth', 'p2')")
            ac.commit()
            ac.close()

            ad = sqlite3.connect(str(env.de_db))
            ad.executescript(ACCOUNTS_DE_SCHEMA_SQL)
            ad.execute("INSERT INTO accounts VALUES (1, 'baly_u', 'app.baly.passenger', NULL, 111)")
            ad.execute("INSERT INTO accounts VALUES (2, 'ur_u', 'iq.gov.ur.urauth', NULL, 222)")
            ad.execute("INSERT INTO grants VALUES (1, 't1', 10480)")
            ad.execute("INSERT INTO grants VALUES (2, 't2', 10485)")
            ad.commit()
            ad.close()

            # Backup BOTH apps via unified backup-app
            snap_baly = env.backup_root / "app.baly.passenger" / "2026-12-13_02-00-00"
            snap_ur = env.backup_root / "iq.gov.ur.urauth" / "2026-12-13_02-00-00"
            rc1, b1 = env.run_json(KV_SH, "backup-app", "app.baly.passenger", to_posix(snap_baly), to_posix(env.backup_root))
            rc2, b2 = env.run_json(KV_SH, "backup-app", "iq.gov.ur.urauth", to_posix(snap_ur), to_posix(env.backup_root))
            self.assertEqual((rc1, rc2), (0, 0))
            self.assertEqual(b1["keystore_entries"], 1)
            self.assertEqual(b2["keystore_entries"], 1)

            # Simulate Format Data + reinstall with brand new UIDs (10801 & 10802)
            write_lf(env.omk_dir / "config.toml", 'root_kek_seed = "FRESH_FORMAT_SEED"\n')
            write_lf(env.omk_dir / "crash_count", "2\n")
            for db_path in (env.omk_db, env.ce_db, env.de_db):
                db_path.unlink()
            # Create stale -wal files to verify post-fs-data script cleans them
            (env.omk_data / "keymaster.db-wal").write_bytes(b"STALE_WAL")
            (env.de_db.parent / "accounts_de.db-wal").write_bytes(b"STALE_WAL")

            cf = sqlite3.connect(str(env.omk_db))
            cf.executescript(OMK_SCHEMA_SQL)
            cf.execute("INSERT INTO keyentry VALUES (1, 0, 0, 1017, ?, 1, ?)", (b"boot_level_key", b"\xff" * 16))
            cf.execute("INSERT INTO blobentry VALUES (1, 1, 1, ?, 1)", (b"BAD_NEW_BOOT_KEY",))
            cf.commit()
            cf.close()

            for dbp, schema in ((env.ce_db, ACCOUNTS_CE_SCHEMA_SQL), (env.de_db, ACCOUNTS_DE_SCHEMA_SQL)):
                cn = sqlite3.connect(str(dbp))
                cn.executescript(schema)
                cn.commit()
                cn.close()

            env.write_abx_ssaid(
                "<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>\n"
                '<settings version="-1">\n'
                '  <setting id="1" name="userkey" value="SYS" package="android" defaultValue="SYS" defaultSysSet="false" tag="null" />\n'
                "</settings>\n<namespaceHashes />\n"
            )
            write_lf(
                env.pkgs_file,
                "app.baly.passenger 10801 0 /data/user/0/app.baly.passenger\n"
                "iq.gov.ur.urauth 10802 0 /data/user/0/iq.gov.ur.urauth\n",
            )

            # Restore BOTH apps back-to-back before reboot!
            rc1, r1 = env.run_json(KV_SH, "restore-app", "app.baly.passenger", to_posix(snap_baly), to_posix(env.backup_root))
            rc2, r2 = env.run_json(KV_SH, "restore-app", "iq.gov.ur.urauth", to_posix(snap_ur), to_posix(env.backup_root))
            self.assertEqual((rc1, rc2), (0, 0), (r1, r2))
            self.assertTrue(r1["cross_format"])
            self.assertTrue(r1["needs_reboot"] and r2["needs_reboot"])

            # Verify staging-status & syntax of generated 99-vdkv-apply.sh
            rc_st, st_before = env.run_json(KV_SH, "staging-status")
            self.assertEqual(rc_st, 0)
            self.assertTrue(st_before["needs_reboot"])
            self.assertTrue(st_before["staged_keymaster"])
            self.assertTrue(st_before["staged_accounts_de"])
            self.assertTrue(st_before["staged_ssaid"])
            self.assertTrue(env.post_fs_script.is_file())
            syn = subprocess.run([SH_BIN, "-n", to_posix(env.post_fs_script)], text=True, capture_output=True)
            self.assertEqual(syn.returncode, 0, syn.stderr)

            # SIMULATE REBOOT: Execute the one-shot post-fs-data script!
            apply_res = subprocess.run(
                [SH_BIN, to_posix(env.post_fs_script)],
                env=env.env(),
                text=True,
                capture_output=True,
            )
            self.assertEqual(apply_res.returncode, 0, apply_res.stderr)

            # 1. Self-deleted & staging cleaned & WALs removed & rollback + log created!
            self.assertFalse(env.post_fs_script.exists(), "One-shot script did NOT self-delete!")
            self.assertFalse(env.staging_dir.exists(), "Staging dir was NOT removed!")
            self.assertFalse((env.omk_data / "keymaster.db-wal").exists())
            self.assertFalse((env.de_db.parent / "accounts_de.db-wal").exists())
            self.assertTrue((env.tmp_dir / "vdkv_apply.log").is_file())
            rollbacks = [p for p in env.tmp_dir.glob("vdkv_rollback_*") if p.is_dir()]
            self.assertEqual(len(rollbacks), 1)
            self.assertTrue((rollbacks[0] / "keymaster.db").is_file())
            self.assertTrue((rollbacks[0] / "accounts_de.db").is_file())
            self.assertTrue((rollbacks[0] / "settings_ssaid.xml").is_file())
            ce_rollbacks = [p for p in env.tmp_dir.glob("vdkv_rollback_ce_*.db") if p.is_file()]
            self.assertGreaterEqual(len(ce_rollbacks), 1)

            # 2. Verify BOTH apps survived in live keymaster.db alongside VAULT_BOOT_KEY!
            km = sqlite3.connect(str(env.omk_db))
            self.assertEqual(km.execute("PRAGMA integrity_check").fetchone()[0], "ok")
            blobs = dict(
                km.execute(
                    "SELECT k.namespace, b.blob FROM keyentry k JOIN blobentry b ON b.keyentryid = k.id"
                ).fetchall()
            )
            self.assertEqual(blobs[1017], b"VAULT_BOOT_KEY")
            self.assertEqual(blobs[10801], b"BALY_SECRET_BLOB")
            self.assertEqual(blobs[10802], b"UR_SECRET_BLOB")
            km.close()

            # 3. Verify BOTH apps aligned identically across live accounts_ce.db and live accounts_de.db!
            ce_f = sqlite3.connect(str(env.ce_db))
            de_f = sqlite3.connect(str(env.de_db))
            ce_ids = dict(ce_f.execute("SELECT type, _id FROM accounts").fetchall())
            de_ids = dict(de_f.execute("SELECT type, _id FROM accounts").fetchall())
            self.assertEqual(ce_ids, de_ids)
            self.assertEqual(len(ce_ids), 2)
            grants = dict(de_f.execute("SELECT auth_token_type, uid FROM grants").fetchall())
            self.assertEqual(grants, {"t1": 10801, "t2": 10802})
            ce_f.close()
            de_f.close()

            # 4. Verify BOTH apps' SSAIDs + <namespaceHashes /> in final live ABX settings_ssaid.xml!
            is_abx, final_xml = env.read_abx_ssaid(env.ssaid_file)
            self.assertTrue(is_abx)
            self.assertIn('name="10801" value="aaaa1111bbbb2222" package="app.baly.passenger"', final_xml)
            self.assertIn('name="10802" value="cccc3333dddd4444" package="iq.gov.ur.urauth"', final_xml)
            self.assertIn("<namespaceHashes />", final_xml.split("</settings>", 1)[1])

            # 5. staging-status now shows needs_reboot=False & apply_log_tail populated
            rc_st2, st_after = env.run_json(KV_SH, "staging-status")
            self.assertEqual(rc_st2, 0)
            self.assertFalse(st_after["needs_reboot"])
            self.assertIn("Applied OhMyKeymint keymaster.db", st_after["apply_log_tail"])

    def test_09_standalone_vault_backup_restore_and_dry_run(self) -> None:
        with tempfile.TemporaryDirectory(prefix="vdkv_vlt_") as td:
            env = MockAndroidEnv(Path(td))
            write_lf(env.omk_dir / "config.toml", 'root_kek_seed = "MASTER_SEED_X"\n')
            write_lf(env.omk_dir / "injector.toml", 'version = 1\nscoop = ["app.baly.passenger"]\n')
            write_lf(env.omk_dir / "keybox.xml", "<AndroidAttestation><Keybox/></AndroidAttestation>\n")
            (env.omk_data / "keymint.dat").write_bytes(b"DAT_MASTER")
            c = sqlite3.connect(str(env.omk_db))
            try:
                c.executescript(OMK_SCHEMA_SQL)
                c.execute("INSERT INTO keyentry VALUES (1, 0, 0, 1017, ?, 1, ?)", (b"boot_level_key", b"\x01" * 16))
                c.execute("INSERT INTO blobentry VALUES (1, 1, 1, ?, 1)", (b"MASTER_BOOT_BLOB",))
                c.execute("INSERT INTO keyentry VALUES (9, 0, 0, 10500, ?, 1, ?)", (b"app_only_key", b"\x02" * 16))
                c.execute("INSERT INTO blobentry VALUES (2, 1, 9, ?, 1)", (b"APP_BLOB",))
                c.commit()
            finally:
                c.close()

            rc, bv = env.run_json(KV_SH, "backup-vault", to_posix(env.backup_root))
            self.assertEqual(rc, 0, bv)
            self.assertEqual(bv["system_key_count"], 1)
            self.assertIn("omk_system_keys.sqlite", bv["files"])

            # Simulate wipe of OMK dir -> restore-vault detects cross_format & stages system keys
            write_lf(env.omk_dir / "config.toml", 'root_kek_seed = "WIPED_NEW_SEED"\n')
            write_lf(env.omk_dir / "crash_count", "5\n")
            rc, rv = env.run_json(KV_SH, "restore-vault", to_posix(env.backup_root))
            self.assertEqual(rc, 0, rv)
            self.assertTrue(rv["cross_format"])
            self.assertTrue(rv["needs_reboot"])
            self.assertIn("MASTER_SEED_X", (env.omk_dir / "config.toml").read_text(encoding="utf-8"))
            self.assertFalse((env.omk_dir / "crash_count").exists())
            self.assertTrue((env.staging_dir / "keymaster.db").is_file())
            self.assertTrue(env.post_fs_script.is_file())

            # Test --dry-run does NOT create staging or post-fs script
            env.run_json(KV_SH, "clear-staging")
            write_lf(env.pkgs_file, "app.baly.passenger 10500 0 /data/user/0/app.baly.passenger\n")
            snap = env.backup_root / "app.baly.passenger" / "s_dry"
            env.write_abx_ssaid(
                "<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>\n"
                '<settings version="-1"><setting id="1" name="10500" value="1234567890abcdef" package="app.baly.passenger" defaultValue="1234567890abcdef" /></settings><namespaceHashes />'
            )
            env.run_json(KV_SH, "backup-ssaid", "app.baly.passenger", to_posix(snap))
            rc_d, rd = env.run_json(
                KV_SH, "restore-app", "app.baly.passenger", to_posix(snap), to_posix(env.backup_root), "--dry-run"
            )
            self.assertEqual(rc_d, 0, rd)
            self.assertTrue(rd["dry_run"])
            self.assertFalse(rd["needs_reboot"])
            self.assertFalse(env.post_fs_script.exists())

    def test_10_live_android17_omk_status_edge_cases(self) -> None:
        """Covers the 3 real Android 17 OhMyKeymint v1.3.0 edge cases caught by verifier."""
        # 1. Default VDKV_OMK_MOD_DIR prefers /data/adb/modules/oh_my_keymint
        omk_src = OMK_SH.read_text(encoding="utf-8")
        self.assertIn("/data/adb/modules/oh_my_keymint", omk_src)

        with tempfile.TemporaryDirectory(prefix="vdkv_a17_") as td:
            env = MockAndroidEnv(Path(td))
            write_lf(env.omk_mod / "module.prop", "id=oh_my_keymint\nversion=1.3.0-7742865\n")
            write_lf(env.omk_dir / "injector.toml", 'version = 1\nscoop = ["app.baly.passenger"]\n')

            # 2a. 2-line crash_count with leading-zero boot UUID matching current boot -> parses count=2
            write_lf(env.boot_id_file, "0045bcef-78d7-4573-b768-538adb5aab17\n")
            write_lf(env.omk_dir / "crash_count", "0045bcef-78d7-4573-b768-538adb5aab17\n2\n")

            # 3a. keystore2 /proc/<pid>/maps maps injector binary path (not payload .so ident)
            write_lf(env.omk_state / "injector.payload", "1137 lib5888bb029b289a9e417686c394b13ab1.so\n")
            maps_dir = env.proc_dir / "1137"
            maps_dir.mkdir(parents=True, exist_ok=True)
            write_lf(
                maps_dir / "maps",
                "7a1000-7a2000 r-xp 00000000 fe:01 123 /data/adb/modules/oh_my_keymint/libs/arm64-v8a/inject\n",
            )

            rc, st = env.run_json(OMK_SH, "status")
            self.assertEqual(rc, 0, st)
            self.assertEqual(st["omk_version"], "1.3.0-7742865")
            self.assertEqual(st["crash_count"], 2)
            self.assertTrue(st["keystore2_injected"], "Failed to detect /data/adb/modules/oh_my_keymint/libs/arm64-v8a/inject in maps")

            # 2b. 2-line crash_count with STALE boot_id (from previous boot) -> must report 0!
            write_lf(env.omk_dir / "crash_count", "1845bcef-78d7-4573-b768-538adb5aab17\n4\n")
            rc, st2 = env.run_json(OMK_SH, "status")
            self.assertEqual(rc, 0, st2)
            self.assertEqual(st2["crash_count"], 0)

            # 2c. Legacy single-line crash_count ("03") -> valid integer JSON 3 (no leading zero!)
            write_lf(env.omk_dir / "crash_count", "03\n")
            rc, st3 = env.run_json(OMK_SH, "status")
            self.assertEqual(rc, 0, st3)
            self.assertEqual(st3["crash_count"], 3)

            # 3b. Also matches direct payload ident in maps, and returns False when neither present
            write_lf(maps_dir / "maps", "7a1000-7a2000 r-xp 00000000 fe:01 123 /memfd:lib5888bb029b289a9e417686c394b13ab1.so\n")
            rc, st4 = env.run_json(OMK_SH, "status")
            self.assertTrue(st4["keystore2_injected"])

            write_lf(maps_dir / "maps", "7a1000-7a2000 r-xp 00000000 fe:01 123 /system/bin/keystore2\n")
            rc, st5 = env.run_json(OMK_SH, "status")
            self.assertFalse(st5["keystore2_injected"])

    def test_11_decoupled_vector_cli_gms_guard_and_vault_sync_fidelity(self) -> None:
        """v1.0.1: independent vector-add/remove/list, Vector GMS Shield, orphan detection,
        vault-status sync, and in_vector_scope preservation on backup/restore."""
        with tempfile.TemporaryDirectory(prefix="vdkv_vec_") as td:
            env = MockAndroidEnv(Path(td))
            write_lf(env.omk_dir / "config.toml", 'root_kek_seed = "SEED_101"\n')
            write_lf(env.omk_dir / "injector.toml", 'version = 1\nscoop = ["com.omk.only", "com.omk.vec"]\n')
            write_lf(env.vector_state / "scope.txt", "com.omk.vec\ncom.orphan.app\n")
            write_lf(
                env.pkgs_file,
                "com.akram.portablekeystore 10355 0 /data/user/0/com.akram.portablekeystore\n"
                "com.omk.only 10501 0 /data/user/0/com.omk.only\n"
                "com.omk.vec 10502 0 /data/user/0/com.omk.vec\n"
                "com.toters.customer 10503 0 /data/user/0/com.toters.customer\n",
            )

            # 1. vector-add blocks protected GMS packages
            for gpkg in ("com.google.android.gms", "com.google.android.gsf", "com.android.vending"):
                rc, j = env.run_json(OMK_SH, "vector-add", gpkg)
                self.assertEqual(rc, 2)
                self.assertFalse(j["ok"])
                self.assertTrue(j["blocked"])
                self.assertEqual(j["error"], "protected_gms_package")

            # 2. vector-list reports orphan_vector_scope accurately
            rc, vl = env.run_json(OMK_SH, "vector-list")
            self.assertEqual(rc, 0, vl)
            self.assertTrue(vl["ok"])
            self.assertTrue(vl["vector_gms_safe"])
            self.assertIn("com.omk.vec", vl["vector_scope"])
            self.assertEqual(vl["orphan_vector_scope"], ["com.orphan.app"])

            # 3. Independent vector-add & vector-remove do NOT touch injector.toml
            rc, va = env.run_json(OMK_SH, "vector-add", "com.toters.customer")
            self.assertEqual(rc, 0, va)
            self.assertTrue(va["in_vector_scope"])
            self.assertIn("com.toters.customer", va["vector_scope"])
            parsed = tomllib.loads((env.omk_dir / "injector.toml").read_text(encoding="utf-8"))
            self.assertNotIn("com.toters.customer", parsed["scoop"])

            rc, vr = env.run_json(OMK_SH, "vector-remove", "com.toters.customer")
            self.assertEqual(rc, 0, vr)
            self.assertFalse(vr["in_vector_scope"])
            self.assertNotIn("com.toters.customer", vr["vector_scope"])
            self.assertIn("com.omk.vec", vr["vector_scope"])

            # 4. Removing from OMK does NOT force-remove Vector by default
            rc, rm = env.run_json(OMK_SH, "remove", "com.omk.vec", "--no-reload")
            self.assertEqual(rc, 0, rm)
            self.assertFalse(rm["vector_synced"])
            self.assertTrue(rm["in_vector_scope"])
            # Re-add com.omk.vec to OMK for vault test
            env.run_json(OMK_SH, "add", "com.omk.vec", "--no-reload")
            env.run_json(OMK_SH, "vector-remove", "com.orphan.app")

            # 5. vault-status transitions: missing_vault -> synced -> out_of_sync
            rc, vs0 = env.run_json(KV_SH, "vault-status", to_posix(env.backup_root))
            self.assertEqual(rc, 0, vs0)
            self.assertEqual(vs0["status"], "missing_vault")
            self.assertFalse(vs0["in_sync"])

            # Seed OMK DB with 1 key for com.omk.only (Vector OFF) and 1 for com.omk.vec (Vector ON)
            c = sqlite3.connect(str(env.omk_db))
            c.executescript(OMK_SCHEMA_SQL)
            c.execute("INSERT INTO keyentry VALUES (1, 0, 0, 1017, ?, 1, ?)", (b"boot_level_key", b"\x01" * 16))
            c.execute("INSERT INTO blobentry VALUES (1, 1, 1, ?, 1)", (b"BOOT_BLOB",))
            c.execute("INSERT INTO keyentry VALUES (10, 0, 0, 10501, ?, 1, ?)", (b"omk_only_key", b"\x02" * 16))
            c.execute("INSERT INTO blobentry VALUES (2, 1, 10, ?, 1)", (b"ONLY_BLOB",))
            c.execute("INSERT INTO keyentry VALUES (20, 0, 0, 10502, ?, 1, ?)", (b"omk_vec_key", b"\x03" * 16))
            c.execute("INSERT INTO blobentry VALUES (3, 1, 20, ?, 1)", (b"VEC_BLOB",))
            c.commit()
            c.close()

            snap_only = env.backup_root / "com.omk.only" / "s1"
            snap_vec = env.backup_root / "com.omk.vec" / "s1"
            rc1, b1 = env.run_json(KV_SH, "backup-keystore", "com.omk.only", to_posix(snap_only), to_posix(env.backup_root))
            rc2, b2 = env.run_json(KV_SH, "backup-keystore", "com.omk.vec", to_posix(snap_vec), to_posix(env.backup_root))
            self.assertEqual((rc1, rc2), (0, 0))
            self.assertFalse(b1["in_vector_scope"])
            self.assertTrue(b2["in_vector_scope"])

            rc, vs1 = env.run_json(KV_SH, "vault-status", to_posix(env.backup_root))
            self.assertEqual(rc, 0, vs1)
            self.assertEqual(vs1["status"], "synced")
            self.assertTrue(vs1["in_sync"])
            self.assertTrue(vs1["has_vector_scope"])
            self.assertEqual(vs1["vector_scope_count"], 1)

            # Mutate live config.toml -> vault-status reports out_of_sync!
            write_lf(env.omk_dir / "config.toml", 'root_kek_seed = "DIFFERENT_SEED"\n')
            rc, vs2 = env.run_json(KV_SH, "vault-status", to_posix(env.backup_root))
            self.assertEqual(rc, 0, vs2)
            self.assertEqual(vs2["status"], "out_of_sync")
            self.assertFalse(vs2["in_sync"])

            # Clear Vector scope & restore com.omk.only and com.omk.vec -> ONLY com.omk.vec enters Vector!
            write_lf(env.vector_state / "scope.txt", "")
            rc, r1 = env.run_json(KV_SH, "restore-keystore", "com.omk.only", to_posix(snap_only), to_posix(env.backup_root))
            self.assertEqual(rc, 0, r1)
            scope_after_only = [s for s in (env.vector_state / "scope.txt").read_text().splitlines() if s]
            self.assertNotIn("com.omk.only", scope_after_only)

            rc, r2 = env.run_json(KV_SH, "restore-keystore", "com.omk.vec", to_posix(snap_vec), to_posix(env.backup_root))
            self.assertEqual(rc, 0, r2)
            scope_after_vec = [s for s in (env.vector_state / "scope.txt").read_text().splitlines() if s]
            self.assertNotIn("com.omk.only", scope_after_vec)
            self.assertIn("com.omk.vec", scope_after_vec)

    def test_12_smart_hw_diagnostics_strongbox_and_shadowed_aliases(self) -> None:
        """v1.0.1: shadowed legacy TEE aliases do not cause false needs_regen;
        StrongBox (security_level=2) sets vector_recommended=True & needs_regen."""
        with tempfile.TemporaryDirectory(prefix="vdkv_diag_") as td:
            env = MockAndroidEnv(Path(td))
            write_lf(
                env.omk_dir / "injector.toml",
                'version = 1\nscoop = ["app.shadowed.ok", "app.strongbox.need", "app.partial.tee"]\n',
            )
            write_lf(env.vector_state / "scope.txt", "")
            write_lf(
                env.pkgs_file,
                "app.shadowed.ok 10601 0 /data/user/0/app.shadowed.ok\n"
                "app.strongbox.need 10602 0 /data/user/0/app.strongbox.need\n"
                "app.partial.tee 10603 0 /data/user/0/app.partial.tee\n",
            )

            # Seed OMK DB
            c = sqlite3.connect(str(env.omk_db))
            c.executescript(OMK_SCHEMA_SQL)
            c.execute("INSERT INTO keyentry VALUES (101, 0, 0, 10601, ?, 1, ?)", (b"key_a", b"\x11" * 16))
            c.execute("INSERT INTO blobentry VALUES (1, 1, 101, ?, 1)", (b"\xaa",))
            c.execute("INSERT INTO keyparameter VALUES (101, 268435458, 3, 1)")
            c.execute("INSERT INTO keyparameter VALUES (101, 805306371, 256, 1)")
            c.execute("INSERT INTO keyentry VALUES (102, 0, 0, 10603, ?, 1, ?)", (b"migrated_key", b"\x11" * 16))
            c.execute("INSERT INTO blobentry VALUES (2, 1, 102, ?, 1)", (b"\xbb",))
            c.commit()
            c.close()

            # Seed Android 17 Hardware persistent.sqlite WITH keyparameter(security_level)
            s = sqlite3.connect(str(env.sys_ks_db))
            s.executescript(OMK_SCHEMA_SQL)
            # 1. app.shadowed.ok: legacy TEE key with SAME alias "key_a" -> shadowed by OMK!
            s.execute("INSERT INTO keyentry VALUES (201, 0, 0, 10601, ?, 1, ?)", (b"key_a", b"\x01" * 16))
            s.execute("INSERT INTO keyparameter VALUES (201, 268435458, 3, 1)")    # EC, TEE (1)
            s.execute("INSERT INTO keyparameter VALUES (201, 805306371, 256, 1)")
            # 2. app.strongbox.need: StrongBox key (security_level=2)!
            s.execute("INSERT INTO keyentry VALUES (202, 0, 0, 10602, ?, 1, ?)", (b"sb_bank_key", b"\x02" * 16))
            s.execute("INSERT INTO keyparameter VALUES (202, 268435458, 3, 2)")    # EC, STRONGBOX (2)
            s.execute("INSERT INTO keyparameter VALUES (202, 805306371, 256, 2)")
            # 3. app.partial.tee: unshadowed TEE key ("old_tee_key" NOT in OMK)
            s.execute("INSERT INTO keyentry VALUES (203, 0, 0, 10603, ?, 1, ?)", (b"old_tee_key", b"\x01" * 16))
            s.execute("INSERT INTO keyparameter VALUES (203, 268435458, 32, 1)")   # AES, TEE (1)
            s.execute("INSERT INTO keyparameter VALUES (203, 805306371, 256, 1)")
            s.commit()
            s.close()

            # Case 1: Shadowed legacy TEE alias -> ready, vector_recommended=False!
            rc, j1 = env.run_json(OMK_SH, "inspect", "app.shadowed.ok")
            self.assertEqual(rc, 0, j1)
            self.assertEqual(j1["readiness"], "ready")
            self.assertEqual(j1["hw_key_count"], 1)
            self.assertEqual(j1["hw_shadowed_count"], 1)
            self.assertEqual(j1["hw_active_count"], 0)
            self.assertEqual(j1["hw_strongbox_count"], 0)
            self.assertFalse(j1["vector_recommended"])
            self.assertEqual(len(j1["hw_keys"]), 1)
            self.assertTrue(j1["hw_keys"][0]["shadowed_by_omk"])
            self.assertFalse(j1["hw_keys"][0]["is_strongbox"])

            # Case 2: StrongBox key -> needs_regen, vector_recommended=True!
            rc, j2 = env.run_json(OMK_SH, "inspect", "app.strongbox.need")
            self.assertEqual(rc, 0, j2)
            self.assertEqual(j2["readiness"], "needs_regen")
            self.assertEqual(j2["hw_strongbox_count"], 1)
            self.assertEqual(j2["hw_active_count"], 1)
            self.assertTrue(j2["vector_recommended"])
            self.assertTrue(j2["hw_keys"][0]["is_strongbox"])
            self.assertEqual(j2["hw_keys"][0]["security_level"], "STRONGBOX")

            # Case 3: Unshadowed TEE key -> needs_regen, vector_recommended=False!
            rc, j3 = env.run_json(OMK_SH, "inspect", "app.partial.tee")
            self.assertEqual(rc, 0, j3)
            self.assertEqual(j3["readiness"], "needs_regen")
            self.assertEqual(j3["hw_active_count"], 1)
            self.assertEqual(j3["hw_shadowed_count"], 0)
            self.assertFalse(j3["vector_recommended"])

            # Verify batch-status matches inspect logic
            rc, bj = env.run_json(OMK_SH, "batch-status")
            self.assertEqual(rc, 0, bj)
            self.assertEqual(bj["apps"]["app.shadowed.ok"]["readiness"], "ready")
            self.assertEqual(bj["apps"]["app.shadowed.ok"]["hw_shadowed"], 1)
            self.assertEqual(bj["apps"]["app.shadowed.ok"]["hw_active"], 0)
            self.assertEqual(bj["apps"]["app.strongbox.need"]["readiness"], "needs_regen")
            self.assertTrue(bj["apps"]["app.strongbox.need"]["vector_recommended"])
            self.assertEqual(bj["apps"]["app.partial.tee"]["readiness"], "needs_regen")
            self.assertFalse(bj["apps"]["app.partial.tee"]["vector_recommended"])

            # Case 4: Same alias has BOTH a shadowed legacy TEE key AND an active StrongBox key!
            s2 = sqlite3.connect(str(env.sys_ks_db))
            s2.execute("INSERT INTO keyentry VALUES (204, 0, 0, 10601, ?, 1, ?)", (b"key_a", b"\x02" * 16))
            s2.execute("INSERT INTO keyparameter VALUES (204, 268435458, 3, 2)")  # STRONGBOX (2) with SAME alias key_a!
            s2.commit()
            s2.close()
            rc, j4 = env.run_json(OMK_SH, "inspect", "app.shadowed.ok")
            self.assertEqual(rc, 0, j4)
            self.assertEqual(j4["hw_key_count"], 2)
            self.assertEqual(j4["hw_shadowed_count"], 1)
            self.assertEqual(j4["hw_strongbox_count"], 1)
            self.assertEqual(j4["hw_active_count"], 1)
            self.assertTrue(j4["vector_recommended"])
            self.assertEqual(j4["readiness"], "needs_regen")

    def test_13_regressions_crlf_vector_zero_key_omk_meta_schema_and_ctl_flags(self) -> None:
        """Regression tests for:
        1) kv_restore_vault CRLF vector_scope.txt
        2) kv_restore_keystore restoring OMK/Vector membership from omk_meta.json when keystore_entries=0
        3) omk_inspect & omk_batch_status when keyparameter lacks security_level column
        4) vdkv-ctl.sh vault-restore --force-seed without explicit root arg."""
        ctl_sh = REPO_ROOT / "common" / "vdkv-ctl.sh"
        with tempfile.TemporaryDirectory(prefix="vdkv_reg_") as td:
            env = MockAndroidEnv(Path(td))
            vault = env.backup_root / "_omk_vault"
            vault.mkdir(parents=True, exist_ok=True)
            write_lf(vault / "config.toml", 'root_kek_seed = "REG_SEED"\n')
            write_lf(env.omk_dir / "config.toml", 'root_kek_seed = "REG_SEED"\n')
            write_lf(env.omk_dir / "injector.toml", 'version = 1\nscoop = []\n')
            write_lf(env.vector_state / "scope.txt", "")
            # 1. Windows CRLF vector_scope.txt -> MUST restore both packages cleanly
            (vault / "vector_scope.txt").write_bytes(b"app.baly.passenger\r\ncom.discord\r\n")
            rc, rv = env.run_json(KV_SH, "restore-vault", to_posix(env.backup_root))
            self.assertEqual(rc, 0, rv)
            self.assertEqual(rv["vector_restored"], ["app.baly.passenger", "com.discord"])

            # 2. 0-key omk_meta.json (in_omk_scoop=True, in_vector_scope=False) -> restores OMK scoop only!
            write_lf(env.pkgs_file, "com.toters.customer 10701 0 /data/user/0/com.toters.customer\n")
            write_lf(env.vector_state / "scope.txt", "")
            snap0 = env.backup_root / "com.toters.customer" / "s0"
            snap0.mkdir(parents=True, exist_ok=True)
            write_lf(
                snap0 / "omk_meta.json",
                json.dumps(
                    {
                        "package": "com.toters.customer",
                        "old_uid": 10699,
                        "keystore_entries": 0,
                        "in_omk_scoop": True,
                        "in_vector_scope": False,
                    }
                ),
            )
            rc, r0 = env.run_json(KV_SH, "restore-keystore", "com.toters.customer", to_posix(snap0), to_posix(env.backup_root))
            self.assertEqual(rc, 0, r0)
            parsed_inj = tomllib.loads((env.omk_dir / "injector.toml").read_text(encoding="utf-8"))
            self.assertIn("com.toters.customer", parsed_inj["scoop"])
            self.assertNotIn("com.toters.customer", (env.vector_state / "scope.txt").read_text(encoding="utf-8"))

            # 3. keyparameter WITHOUT security_level column -> must NOT silently swallow error!
            s = sqlite3.connect(str(env.sys_ks_db))
            s.execute("CREATE TABLE keyentry (id INTEGER PRIMARY KEY, domain INTEGER, namespace INTEGER, alias BLOB, state INTEGER)")
            s.execute("CREATE TABLE keyparameter (keyentryid INTEGER, tag INTEGER, data ANY)")
            s.execute("INSERT INTO keyentry VALUES (1, 0, 10701, ?, 1)", (b"legacy_hw",))
            s.execute("INSERT INTO keyparameter VALUES (1, 268435458, 32)")
            s.commit()
            s.close()
            rc, ji = env.run_json(OMK_SH, "inspect", "com.toters.customer")
            self.assertEqual(rc, 0, ji)
            self.assertEqual(ji["hw_key_count"], 1)
            self.assertEqual(ji["readiness"], "needs_regen")
            rc, jb = env.run_json(OMK_SH, "batch-status")
            self.assertEqual(rc, 0, jb)
            self.assertEqual(jb["apps"]["com.toters.customer"]["hw_keys"], 1)
            self.assertEqual(jb["apps"]["com.toters.customer"]["readiness"], "needs_regen")

            # 4. vdkv-ctl.sh vault-restore --force-seed (implicit backup_root from config)
            cfg_root = to_posix(env.backup_root)
            if len(cfg_root) >= 2 and cfg_root[1] == ":":
                cfg_root = "/" + cfg_root[0].lower() + cfg_root[2:]
            rc_cfg, cfg_res = env.run_json(ctl_sh, "config-set", "--backup-root", cfg_root)
            self.assertEqual(rc_cfg, 0, cfg_res)
            c = sqlite3.connect(str(vault / "omk_system_keys.sqlite"))
            c.executescript(OMK_SCHEMA_SQL)
            c.execute("INSERT INTO keyentry VALUES (1, 0, 0, 1017, ?, 1, ?)", (b"boot_level_key", b"\x01" * 16))
            c.commit()
            c.close()
            rc, rv2 = env.run_json(ctl_sh, "vault-restore", "--force-seed")
            self.assertEqual(rc, 0, rv2)
            self.assertTrue(rv2["ok"])
            self.assertTrue(rv2["needs_reboot"])
            self.assertTrue((env.staging_dir / "keymaster.db").is_file())


if __name__ == "__main__":
    unittest.main(verbosity=2)
