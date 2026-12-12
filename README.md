# VD-KeyVault

[![Platform](https://img.shields.io/badge/Android-12%E2%80%9317%20(API%2031%E2%80%9337)-3DDC84?logo=android&logoColor=white)](https://github.com/Akramx15/vd-keyvault)
[![ABI](https://img.shields.io/badge/ABI-arm64--v8a-0284C7)](bin/arm64-v8a/PROVENANCE.json)
[![Root](https://img.shields.io/badge/Root-KernelSU%20%7C%20APatch%20%7C%20Magisk-14B8A6)](customize.sh)
[![License](https://img.shields.io/badge/License-Apache--2.0-4F46E5)](LICENSE)
[![Build & Verify](https://github.com/Akramx15/vd-keyvault/actions/workflows/build.yml/badge.svg)](https://github.com/Akramx15/vd-keyvault/actions/workflows/build.yml)

**Zero-Hang Android 12–17 Backup & Restore + OhMyKeymint Portable Keystore Manager for KernelSU, APatch, and Magisk WebUI.**

Back up and restore **Split APKs, Private/DE/External App Data, Portable `AndroidKeyStore` Keys (`OhMyKeymint`), `AccountManager` Credentials (`CE` + `DE`), and Android 17 Dual-Root ABX `SSAID`s**—100% on-device, completely offline, and built from the ground up so apps survive **Format Data** and **ROM changes**.

> **[اقرأ الدليل العربي الكامل (Arabic Guide)](README.ar.md)** · **[EN/AR Format-Survival Playbook](docs/GUIDE.md)** · **[Project Website & Interactive Checklist](https://akramx15.github.io/vd-keyvault/)** · **[VD-Backup v1.25 Freeze Audit](docs/VD_BACKUP_AUDIT.md)**

---

## Architecture Overview

```mermaid
flowchart LR
    UI["KernelSU / APatch WebUI<br/>Offline EN + العربية RTL<br/>Timeout Watchdog + 900ms Poll"] --> CTL["common/vdkv-ctl.sh<br/>Unified JSON Router"]
    CTL --> JOBS["common/vdkv-jobs.sh<br/>Detached Background Runner<br/>setsid + Atomic status.json"]
    JOBS --> BKP["common/vdkv-backup.sh<br/>& vdkv-storage.sh<br/>GNU tar + zstd/gzip + Split APK<br/>Multi-Snapshot + Neo (Hf) Reader"]
    JOBS --> KV["common/vdkv-keyvault.sh<br/>& vdkv-omk.sh<br/>OMK keymaster.db UID Remap<br/>boot_level_key Sync + Accounts CE/DE<br/>Android 17 ABX SSAID + Vector Sync"]
    KV --> POSTFS["/data/adb/post-fs-data.d/<br/>99-vdkv-apply.sh<br/>Atomic Early-Boot Apply<br/>Auto Rollback + Self-Delete"]
    BKP --> DONE["Format-Proof &<br/>ROM-Change Ready"]
    POSTFS --> DONE
```

### Why VD-KeyVault Never Freezes in KernelSU WebUI

A deep static audit of VD-Backup v1.25 ([`docs/VD_BACKUP_AUDIT.md`](docs/VD_BACKUP_AUDIT.md)) identified 7 architectural causes behind KernelSU WebUI hangs (serial `ksu.exec` bridge saturation, zero-timeout promises, synchronous `vdlu` network checks on WebUI open, heavy `app_process` DEX icon storms, `O(N)` `jq` fork loops, unguarded `setInterval` poll pileups, and synchronous recursive `/sdcard` sweeps).

VD-KeyVault eliminates all 7:
- **Strictly async detached jobs:** `job-start-backup` / `job-start-restore` return a `job_id` in `< 100 ms` via `setsid nohup ... </dev/null >>job.log 2>&1 &`.
- **Guarded WebUI bridge:** Per-call timeout watchdogs, request coalescing, priority Cancel queue, and chained `setTimeout` polling (at most 1 poll in flight).
- **100% offline & lean:** Zero `vdlu` auto-updater, zero network calls, zero `app_process` DEX icon extraction — only **14.53 MB** of provenance-verified `arm64-v8a` core binaries (`tar`, `zstd`, `gzip`, `sqlite3`, `jq`, `abx2xml`, `xml2abx`, `openssl`).
- **Android 12–17 hardened:** Isolated `LD_LIBRARY_PATH` per binary (never poisons `/system/bin/pm` or `dumpsys`), 64-bit `jq`/`awk` byte math (immune to `mksh` 32-bit `>2 GiB` overflow), and Android 17 dual-root `<namespaceHashes />` ABX preservation.

---

## Feature Comparison

| Feature | VD-KeyVault v1.0.0 | VD-Backup v1.25 | Neo Backup |
|---|:---:|:---:|:---:|
| **Zero-Hang Async KernelSU WebUI** | ✅ Detached jobs + Cancel | ❌ Serial bridge freezes | Native APK |
| **Multi-Snapshot History (Never Overwrites)** | ✅ Dated + custom labels | ⚠️ Single-slot focus | ✅ Yes |
| **Neo Backup (`Hf`) Folder Restore** | ✅ Auto-detect `.tar.zst` | ❌ No | ✅ Native |
| **Split APK Restore on Android 17** | ✅ `pm install-create/write/commit` | ⚠️ Legacy paths | ✅ Yes |
| **OhMyKeymint Keystore Backup & UID Remap** | ✅ On-device SQLite merge | ❌ No | ❌ No |
| **Cross-Format `boot_level_key` Vault Sync** | ✅ Automatic `_omk_vault` seed | ❌ No | ❌ No |
| **Vector Portable Keystore Auto-Scope Sync** | ✅ 1-tap toggle + hot-reload | ❌ No | ❌ No |
| **AccountManager (`CE` + `DE`) Merge** | ✅ Aligned `_id` + UID grants | ❌ No | ❌ No |
| **Android 17 Dual-Root ABX `SSAID`** | ✅ Preserves `<namespaceHashes />` | ❌ Strips `<namespaceHashes />` | ⚠️ Partial |
| **EvoX PIF / TrickyStore GMS Safety Shield** | ✅ Blocks GMS/GSF/Play Store | ❌ N/A | ❌ N/A |
| **Bilingual EN (LTR) + العربية (RTL) WebUI** | ✅ Built-in + Demo Preview Mode | ⚠️ Partial | ⚠️ Partial |
| **Flash-Time `SHA256SUMS` Integrity Check** | ✅ Built into `customize.sh` | ✅ Sidecar gate | N/A |

---

## Quick Start

### 1. Requirements
- **Device:** Android 12–17 (`API 31–37`), `arm64-v8a`
- **Root:** KernelSU / KernelSU Next / APatch / Magisk (with WebUI support)
- **For Portable Keystore Survival:** [OhMyKeymint v1.3.0+](https://github.com/qwq233/OhMyKeymint) + Vector (LSPosed) + bundled `extras/PortableKeystore.apk`

### 2. Install Module & Companion APK
1. Flash `VD-KeyVault-v1.0.0-arm64-v8a.zip` in KernelSU / APatch / Magisk and reboot.
2. Install the bundled **Portable Keystore** Vector module and enable it in **Vector Manager**:
   ```sh
   pm install -r /data/adb/modules/vd_keyvault/extras/PortableKeystore.apk
   ```
3. Open **VD-KeyVault WebUI** from your root manager.

### 3. Make Any App Survive Format Data (4 Steps)
1. **OMK Keys tab → App Scoop Manager:** Toggle your app **ON** (auto-updates `injector.toml`, syncs `com.akram.portablekeystore` Vector scope, and hot-reloads without reboot).
2. **One-time key regeneration:** Clear the app's data once (or fresh install) and sign in normally so keys are generated inside OhMyKeymint instead of Hardware TEE.
3. **Verify:** Tap **Inspect** on the app and confirm green **`Ready for Format & ROM Change`** (`OMK Keys > 0`, `HW TEE Keys = 0`, `Portable`).
4. **Backup:** Tap **Backup OMK Master Vault**, then create a full snapshot (`APK + Data + Keystore + AccountManager + SSAID`) and copy the backup folder off `/sdcard` (to PC or USB) before wiping!

> Need the full post-format & ROM-change restore order? See **[`docs/GUIDE.md`](docs/GUIDE.md)** (English & Arabic) or **[`README.ar.md`](README.ar.md)**.

---

## On-Device JSON CLI Reference (`common/vdkv-ctl.sh`)

All WebUI actions go through a single root CLI entrypoint (`/data/adb/modules/vd_keyvault/common/vdkv-ctl.sh`) returning machine-readable JSON:

```sh
CTL=/data/adb/modules/vd_keyvault/common/vdkv-ctl.sh

# Health, config & diagnostics
sh "$CTL" ping
sh "$CTL" self-test
sh "$CTL" config-get

# App list, folder browser & backup discovery (VD-KeyVault + Neo Backup Hf)
sh "$CTL" list-apps --filter user
sh "$CTL" browse-dir /sdcard/Download
sh "$CTL" scan-backups /sdcard/Download/Hf

# OhMyKeymint + Vector + Readiness Inspector
sh "$CTL" omk-status
sh "$CTL" omk-add app.baly.passenger
sh "$CTL" omk-inspect app.baly.passenger
sh "$CTL" omk-reload injector

# Master OMK Vault (config.toml + keymint.dat + boot_level_key system rows)
sh "$CTL" vault-backup /sdcard/Download/VDKeyVault
sh "$CTL" vault-restore /sdcard/Download/VDKeyVault

# Async background jobs
sh "$CTL" job-list 20
sh "$CTL" job-status <job_id>
sh "$CTL" job-cancel <job_id>
```

---

## Building & Testing Locally

```sh
# 1. Run unit tests (Python 3.10+)
python3 -m unittest discover -s tests -p "test_*.py" -v

# 2. Build & cryptographically verify the flashable module zip
python3 scripts/package_module.py
# Produces:
#   dist/VD-KeyVault-v1.0.0-arm64-v8a.zip
#   dist/VD-KeyVault-v1.0.0-arm64-v8a.zip.sha256

# 3. Preview the WebUI on desktop browser (auto-activates Android 17 Mock Mode)
python3 -m http.server 8080 -d webroot
# Open http://localhost:8080
```

---

## FAQ

<details>
<summary><strong>Can VD-KeyVault rescue keys that were already created in Hardware TEE before installing OhMyKeymint?</strong></summary>

No. Hardware TEE / Samsung eSE StrongBox keys are wrapped by non-exportable hardware keys (`HUK`). Add the app to OhMyKeymint + Vector first, clear its data once, and log in again — every key created from that point forward is stored portably inside OhMyKeymint.
</details>

<details>
<summary><strong>Will VD-KeyVault break Evolution X built-in Play Integrity Fix (PIF) or TrickyStore?</strong></summary>

No. VD-KeyVault enforces a built-in **GMS Safety Shield** that blocks `com.google.android.gms`, `com.google.android.gsf`, and `com.android.vending` from being added to OhMyKeymint `scoop`, keeping your ROM's built-in PIF / TrickyStore attestation pipeline completely untouched.
</details>

<details>
<summary><strong>Why does restoring Keystore, AccountManager, or SSAID ask for a reboot?</strong></summary>

`keymaster.db`, `accounts_de.db`, and `settings_ssaid.xml` are cached in memory by Android system daemons while booted. VD-KeyVault stages the merged files in `/data/adb/vdkv/staging/` and writes a self-deleting one-shot script `/data/adb/post-fs-data.d/99-vdkv-apply.sh` that swaps them atomically during early boot before OhMyKeymint and Android services start (saving timestamped rollbacks in `/data/local/tmp/vdkv_rollback_*` and logging to `/data/local/tmp/vdkv_apply.log`).
</details>

<details>
<summary><strong>Does uninstalling VD-KeyVault delete my backups or OhMyKeymint keys?</strong></summary>

Never. `uninstall.sh` removes only VD-KeyVault's runtime state (`/data/adb/vdkv` and any pending `99-vdkv-apply.sh` hook). Your backups on `/sdcard` and your OhMyKeymint configuration remain completely untouched.
</details>

<details>
<summary><strong>Is it safe to upload my backup folder to cloud storage or GitHub?</strong></summary>

**Never upload `_omk_vault/config.toml` publicly.** It contains `root_kek_seed` and `kak_seed` (the software master keys that unwrap your backed-up Keystore blobs). Always keep your backup directory private or encrypt it before storing it off-device.
</details>

---

## Credits & License

Licensed under the **[Apache License 2.0](LICENSE)** — Copyright © 2026 **Akramx15**.

VD-KeyVault is an independent, ground-up project built with explicit gratitude and attribution to:
- **[VD171/VD-Backup](https://github.com/VD171/VD-Backup)** (AGPL-3.0-or-later) — KernelSU WebUI backup module inspiration and curated Termux `arm64-v8a` binary provenance.
- **[qwq233/OhMyKeymint](https://github.com/qwq233/OhMyKeymint)** (James Clef) — Standalone software KeyMint implementation that VD-KeyVault manages externally on-device (VD-KeyVault does not bundle OhMyKeymint binaries and is not affiliated with or endorsed by qwq233).
- **[Neo Backup](https://github.com/NeoApplications/Neo-Backup)** — Multi-snapshot UX inspiration and legacy `Hf` archive interoperability.
- **[Termux](https://termux.dev/)** & **[rhythmcache/android-xml-converter](https://github.com/rhythmcache/android-xml-converter)** — Unmodified `arm64-v8a` binaries recorded in [`bin/arm64-v8a/PROVENANCE.json`](bin/arm64-v8a/PROVENANCE.json) and [`NOTICE`](NOTICE).
