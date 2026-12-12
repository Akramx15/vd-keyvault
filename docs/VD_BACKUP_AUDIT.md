# VD-Backup v1.25 Deep Audit & VD-KeyVault Architecture Notes

> **Audited artifact (read-only):** `VD-Backup-v1.25-arm64-v8a-full.zip` (60,949,146 bytes, upstream `VD171/VD-Backup`, `AGPL-3.0-or-later`)
> **Companion reference (read-only):** `OhMyKeymint-release-arm64-v8a-1.3.0-7742865.zip` (`qwq233/OhMyKeymint`)
> **Target module:** `VD-KeyVault` (`id=vd_keyvault`, `v1.0.0`, `arm64-v8a`, Android 12–17 / API 31–37)

---

## 1. Executive Summary

VD-Backup v1.25 is a feature-rich root backup module with a curated Termux `arm64-v8a` binary toolchain, but it frequently **freezes, stalls, or becomes unresponsive in KernelSU WebUI**. Deep static inspection of `webroot/scripts.js`, `webroot/vdlu.js`, `scripts/common.sh`, `scripts/helper.sh`, `scripts/worker.sh`, `customize.sh`, and `service.sh` shows that the freezes are **architectural**, caused by the interaction between **KernelSU's single-threaded serial `ksu.exec` bridge** and seven specific behaviors in VD-Backup (startup call storms, zero-timeout promises, synchronous VDLU auto-update network calls on WebUI open, heavy `app_process` DEX invocations, synchronous recursive disk walks, unguarded `setInterval` pollers, and main-thread DOM thrashing).

VD-KeyVault keeps the proven, provenance-verified **core `arm64-v8a` binaries** (`tar`, `zstd`, `gzip`, `sqlite3`, `jq`, `abx2xml`, `xml2abx`, `openssl` + their 15 required `.so` libraries = **14.53 MB uncompressed**), discards 150.82 MB of unused cloud/updater bloat (`rclone`, `restic`, `mtproto-store`, `vdlu`), and rebuilds the shell engines and WebUI around a **strictly non-blocking async job architecture**.

---

## 2. Complete `bin/arm64-v8a/` Binary & Shared-Library Audit

### 2.1 Binaries Shipped in Upstream VD-Backup v1.25 (18 executables)

| Binary | Size (Bytes) | Upstream Source / Version | ELF Linkage (`DT_NEEDED`) | Extracted into VD-KeyVault? |
|---|---:|---|---|---|
| `abx2xml` | 735,008 | `rhythmcache/android-xml-converter` (`build-11`) | Static (`interp=None`) | **YES** (standalone ABX XML decoder) |
| `xml2abx` | 757,496 | `rhythmcache/android-xml-converter` (`build-11`) | Static (`interp=None`) | **YES** (standalone ABX XML encoder) |
| `tar` | 467,080 | Termux `tar` `1.35-3` | `libandroid-glob`, `libacl`, `libandroid-selinux`, `libiconv`, `libc` | **YES** (GNU tar with `--xattrs --acls --selinux`) |
| `zstd` | 189,336 | Termux `zstd` `1.6.0` | `libzstd.so.1`, `libz.so.1`, `liblzma.so.5`, `libc` | **YES** (fast compression + Neo Backup `.tar.zst`) |
| `gzip` | 87,600 | Termux `gzip` `1.15` | `libc` | **YES** (gzip compression option) |
| `sqlite3` | 1,628,752 | Termux `sqlite` `3.55.0` | `libz.so.1`, `libm`, `libreadline.so.8`, `libdl`, `libc` | **YES** (OMK `keymaster.db`, `accounts_*.db`, `persistent.sqlite`) |
| `jq` | 23,648 | Termux `jq` `1.8.2` | `libjq.so`, `libonig.so`, `libc` | **YES** (JSON generation/parsing + 64-bit math) |
| `openssl` | 958,568 | Termux `openssl-tool` `1:3.6.5` | `libssl.so.3`, `libcrypto.so.3`, `libc` | **YES** (hashing / 62-bit random IDs / crypto) |
| `busybox` | *(absent)* | — | — | **NOT SHIPPED** — use `/data/adb/ksu/bin/busybox`, `/data/adb/magisk/busybox`, `/data/adb/ap/bin/busybox`, or `/system/bin/toybox` |
| `rclone` | 87,816,048 | Termux `rclone` `1.76.1` | `libdl`, `liblog`, `libc` | Pruned (87.8 MB cloud-only binary) |
| `restic` | 53,288,816 | Termux `restic` `0.20.0` | `liblog`, `libdl`, `libc` | Pruned (53.3 MB cloud-only binary) |
| `age` | 4,742,992 | Termux `age` `1:1.4.0` | `liblog`, `libdl`, `libc` | Pruned (unused in local KeyVault engine) |
| `age-keygen` | 2,843,592 | Termux `age` `1:1.4.0` | Dynamic (`needed=[]`) | Pruned |
| `mtproto-store` | 3,357,444 | `mtproto-store` `v1.3.0` | Static (`interp=None`) | Pruned (Telegram cloud only) |
| `rsync` | 495,408 | Termux `rsync` `3.5.2` | `libpopt`, `libiconv`, `libidn2`, `liblz4`, `libzstd`, `libxxhash`, `libcrypto`, `libz` | Pruned |
| `ssh` | 336,408 | Termux `openssh` `10.6p2` | `libtermux-auth`, `liblog`, `libz` | Pruned |
| `sftp` | 192,520 | Termux `openssh` `10.6p2` | `libandroid-support`, `libedit` | Pruned |
| `curl` | 313,864 | Termux `curl` `8.24.0` | `libcurl`, `libz` | Pruned (offline-only design; no auto-updater) |
| `script` | 70,328 | Termux `util-linux` `2.42.4` | `libc` | Pruned (PTY helper only needed for `age`) |

### 2.2 Transitive Shared Library Closure Extracted into `bin/arm64-v8a/lib/` (15 `.so` files)

All dynamically linked Termux binaries carry `DT_RUNPATH=/data/data/com.termux/files/usr/lib`. On devices without Termux installed, they **require** `LD_LIBRARY_PATH="$MODDIR/bin/arm64-v8a/lib"` to resolve their dependencies:

- **For `tar`:** `libacl.so`, `libandroid-glob.so`, `libandroid-selinux.so`, `libpcre2-8.so`, `libiconv.so`
- **For `zstd`:** `libzstd.so.1`, `libz.so.1`, `liblzma.so.5`
- **For `sqlite3`:** `libz.so.1`, `libreadline.so.8`, `libandroid-support.so`, `libncursesw.so.6`
- **For `jq`:** `libjq.so`, `libonig.so`
- **For `openssl`:** `libssl.so.3`, `libcrypto.so.3`

Every extracted binary and `.so` file was verified byte-for-byte against upstream `PROVENANCE.json` and `.sha256` sidecars (23 files total, **14.53 MB** uncompressed vs 165.35 MB upstream). Full provenance is preserved in `bin/arm64-v8a/PROVENANCE.json` and `licenses/BINARY_PROVENANCE.json`.

---

## 3. Exact Root Causes of VD-Backup v1.25 WebUI Hangs & Freezes

### RC-1: KernelSU Serial `ksu.exec` Bridge Saturation + Zero Timeout Watchdog
- **Evidence:**
  - `webroot/scripts.js:43-55`: `execCommand(cmd)` wraps `ksu.exec(cmd, "{}", cb)` in a `Promise` with **no timeout**, **no cancellation**, and **no in-flight coalescing**. If any shell command blocks (network hang, D-state `/proc` read, stalled `app_process`), the promise never settles.
  - `webroot/scripts.js:3417-3420` & `3580`: VD-Backup's own comments confirm that KernelSU's WebUI root bridge **serializes `ksu.exec` calls one-at-a-time**. A single slow command freezes the entire queue — app list, tab switches, progress polls, and Cancel buttons all stall behind it.
  - `webroot/scripts.js:3575-3591` (`boot()`): On `DOMContentLoaded`, VD-Backup immediately enqueues an avalanche of 10+ shell calls (`initVdlu()`, `config-get`, `ping`, `list-users`, `list-apps`, `backup-index`, `overview`, `list-ops`, `dests-list`, `remote-list` [which spawns the 87 MB `rclone` binary], `pass-status`, `verifier-health`, `sanitize`, and `update-check`).
- **VD-KeyVault Fix:**
  - Every `ksu.exec` call in `webroot/api.js` MUST have a strict **timeout watchdog** (e.g., 12–15s for normal reads, 5s for status polls) that cleans up `window[cb]` and rejects gracefully on timeout.
  - Strictly **lazy-load** per tab (only query data needed for the active tab), never fire a boot-time call storm, and serialize/coalesce UI requests cleanly.

### RC-2: VDLU Auto-Updater Runs Synchronously on WebUI Open & Boot (Freeze + Fork-Overwrite Hazard)
- **Evidence:**
  - `vdlu/config.default:1-3`: Ships with `auto_on_webui_open=1` and `auto_on_reboot=1` pointing to `https://vd171.github.io/VD-Modules/VD-Backup`.
  - `webroot/scripts.js:3575` calls `initVdlu()` -> `VDLU.onWebUIOpen()` (`webroot/vdlu.js:629-650`) -> `autoUpdate()` -> `check()` (`vdlu.js:487-499`), which runs `sh $MODDIR/vdlu/update.sh check 2>&1` **synchronously on the serial `ksu.exec` bridge** on every WebUI open! When the phone is offline, behind a captive portal, or GitHub is slow, `curl` stalls the entire WebUI queue.
  - `service.sh:84-107` spawns `vdlu/update.sh boot` on every reboot, which can live-overwrite module files in `/data/adb/modules/...` and race active operations via `apply.busy` and `vdlu/lock.d`.
- **VD-KeyVault Fix:**
  - **Completely remove `vdlu/`**, `vdlu.js`, `vdlu.css`, `vdlu-i18n/`, and upstream `updateJson`.
  - `customize.sh` actively strips any legacy `vdlu` directory if present. VD-KeyVault performs **zero network calls** on boot or WebUI open.

### RC-3: Synchronous Recursive Disk Walks & Per-Snapshot Subprocess Storms Inside `ksu.exec`
- **Evidence:**
  - `webroot/scripts.js:3584` calls `helper("sanitize")` on **every** WebUI boot; `scripts/helper.sh:478-498` runs `chown -R`, `restorecon -R`, and `chmod -R ug+rwX` across every `/data/media/*/VDBackup` tree synchronously inside `ksu.exec`.
  - `webroot/scripts.js:194` calls `loadOverview()` on **every** switch to the Apps tab; `scripts/helper.sh:1223-1269` executes `du -sk` over every backup root plus nested directory loops synchronously.
  - `scripts/helper.sh:1090-1147` (`list-backups`) forks `jq` **3–5 times per snapshot** (plus `age -d` for every encrypted backup) inside a shell `for` loop — VD-Backup's own comment at `helper.sh:1070` acknowledges this costs **~43 seconds** on large collections!
- **VD-KeyVault Fix:**
  - **Never** run recursive `chown -R`/`restorecon -R` or `du -sk` on WebUI open or tab switch.
  - `common/vdkv-storage.sh` scans directories with single-pass metadata reads (reading `manifest.json` / Neo Backup `.properties` efficiently, avoiding O(N) `jq` fork storms, and bypassing FUSE via `/data/media/0` when safe).

### RC-4: Heavy `app_process` (`vdbackup_helper.dex`) Cold Starts & Scroll-Triggered Icon Storms
- **Evidence:**
  - `scripts/helper.sh:620-632`: Cold `list-apps` invokes `app_process -Djava.class.path="$MODDIR/etc/vdbackup_helper.dex" ...`, parsing `resources.arsc` for every package (upstream comment admits `~7 s` cold; on Android 16/17 SELinux/ART restrictions on `adb_data_file` DEX paths can cause hangs or crashes).
  - `webroot/scripts.js:281-305` & `scripts/helper.sh:667-699`: Scrolling the app list fires `helper("icons")` every 40 apps via `IntersectionObserver`, spawning another `app_process` JVM per batch directly on the serial `ksu.exec` bridge while the user is trying to tap buttons.
- **VD-KeyVault Fix:**
  - Fast single-pass `pm list packages -f -U` (with clean env) in `common/vdkv-backup.sh` — **zero `app_process` DEX dependency**, completing in `< 300 ms` even with 400+ apps.
  - Use lightweight deterministic SVG/monogram app avatars in WebUI instead of spawning `app_process` icon extractors over `ksu.exec`.

### RC-5: Unbounded Synchronous Blocking Verbs & Pipe-Holding Background Spawns
- **Evidence:**
  - `scripts/helper.sh:210-224` (`drive_hcmd`) and `1522-1529` (`dest-test` gdrive) busy-sleep up to **120 seconds** (`while [ ! -f "$_dres.done" ] && [ "$_di" -lt 120 ]; do sleep 1`) directly inside `ksu.exec`.
  - `scripts/helper.sh:706-760` (`telegram-list`, `rclone-list`, `snapshot-list`, `gdrive-list`) and `1519-1521` execute synchronous network RPCs with no timeout.
  - `scripts/helper.sh:1464-1472` (`remote-authorize`) sleeps up to 10 seconds inside `ksu.exec`.
  - `webroot/vdlu.js:458,476` launches `( ... update.sh run >/dev/null 2>&1 &) ; echo started` **without `setsid` or `</dev/null`** — inherited file descriptors can prevent `ksu.exec` from observing EOF and hang until the background task finishes.
- **VD-KeyVault Fix:**
  - Every backup and restore runs via `common/vdkv-jobs.sh` using **`setsid nohup ... </dev/null >>job.log 2>&1 &`**, immediately returning `{"ok":true,"job_id":"..."}` in `< 100 ms` with all standard FDs cleanly detached.
  - Zero network calls, zero multi-second sleep loops inside `common/vdkv-ctl.sh`.

### RC-6: Unthrottled `setInterval` Polling Backlog + Synchronous Multi-List DOM Thrashing
- **Evidence:**
  - `webroot/scripts.js:1873-1967` (`trackOp`): Uses `setInterval(..., 1000)` with **no in-flight guard**. Whenever the serial `ksu.exec` bridge is busy for > 1 second, `setInterval` keeps pushing duplicate `helper("progress")` calls into the queue every second. When the user taps **Cancel** (`scripts.js:1867`), `helper("cancel")` gets buried behind dozens of queued `progress` polls!
  - `webroot/scripts.js:401-409`: `loadApps()` synchronously runs `renderApps()`, `buildBlockPicker()`, and `buildAppItemsPicker()` back-to-back in one turn, mutating DOM nodes one-by-one (`ul.appendChild(li)`) across 300–500+ apps x 3 lists (~1,500+ DOM rows), blocking Android WebView's main thread.
- **VD-KeyVault Fix:**
  - Use **chained `setTimeout`** (never `setInterval`) for job polling (`900 ms` delay *after* the previous `job-status` call resolves), guaranteeing at most **1** status poll in flight at any moment.
  - Render app lists using `DocumentFragment` + chunked/incremental rendering (`requestAnimationFrame`) with debounced client-side filtering.

### RC-7: Stale Locks, Unchecked PID Reuse & Background Heartbeat Loops
- **Evidence:**
  - `scripts/common.sh:103-115`: Cross-tool `SMLOCK=/data/adb/.vdsysmount.lock` spins up to 10s (`50 * 0.2s`) inside `ksu.exec` on lock contention.
  - `service.sh:70-76`: Spawns a permanent `while :; do ... sleep 900; done` background scheduler loop that runs `helper.sh scheduler-tick` every 15 minutes indefinitely.
  - Stale `.pid` files after reboot or SIGKILL can match recycled PIDs if `boot_id` is not verified.
- **VD-KeyVault Fix:**
  - `service.sh` is strictly **one-shot** (no permanent background loop), cleans stale lock files, and reconciles orphaned `running`/`queued` jobs using `/proc/sys/kernel/random/boot_id` verification before exiting cleanly.
  - Job status updates use **atomic write-to-temp + `mv`** (`status.json.tmp.$$` -> `status.json`) so readers never observe half-written JSON.

---

## 4. Critical Android 12–17 Platform Traps (Engineering Reference)

These low-level findings from VD-Backup's scripts and Android 17 (`SDK 37`) testing MUST be respected by all VD-KeyVault shell engines:

1. **CRITICAL — `LD_LIBRARY_PATH` Poisons Android `app_process` Tools (`pm`, `dumpsys`, `cmd`, `am`, `/system/bin/abx2xml`):**
   - Because `bin/arm64-v8a/lib/` contains Termux's `libz.so.1` and `libcrypto.so.3`, **globally exporting `LD_LIBRARY_PATH="$MODDIR/bin/arm64-v8a/lib"` causes ART/binder crashes or hangs** when invoking `/system/bin/pm`, `/system/bin/dumpsys`, `/system/bin/cmd`, `/system/bin/am`, or `/system/bin/abx2xml`!
   - **Rule:** NEVER export `LD_LIBRARY_PATH` globally. Either pass `LD_LIBRARY_PATH="$BIN_DIR/lib"` per-command via wrapper helpers (e.g., `vdkv_jq() { LD_LIBRARY_PATH="$BIN_DIR/lib" "$BIN_DIR/jq" "$@"; }`) **AND/OR** wrap every Android framework command with `/system/bin/env -u LD_LIBRARY_PATH -u LD_PRELOAD PATH=/system/bin:/system_ext/bin:/vendor/bin:/product/bin /system/bin/<cmd>`.
2. **`mksh` 32-Bit Signed Integer Overflow (> 2 GiB):**
   - Android's `/system/bin/sh` (`mksh`) uses 32-bit integers in `$(( ... ))` and `[ ... -gt ... ]`. Any byte size above 2,147,483,647 bytes overflows (breaking `free_bytes` and large app size checks).
   - **Rule:** Perform all byte-size multiplication, summation, and comparisons with 64-bit `jq` or `awk` (or keep values in KiB until formatted).
3. **Android 17 Dual-Root `settings_ssaid.xml` Bug in Upstream VD-Backup (`worker.sh:102-129`):**
   - Upstream VD-Backup's `ssaid_restore()` strips everything outside `<settings>...</settings>`, **silently deleting Android 17's trailing `<namespaceHashes />` root element**.
   - **Rule:** `common/vdkv-keyvault.sh` MUST preserve `<namespaceHashes />` verbatim when updating/inserting `<setting name="<new_uid>" ... package="<pkg>" />`.
4. **FUSE `/sdcard` Overhead vs Direct `/data/media/0` Access:**
   - Reading/scanning backups through FUSE (`/sdcard/...` or `/storage/<UUID>/...`) incurs significant per-stat overhead. Mapping internal storage reads to `/data/media/0/...` (and external SD/USB to `/mnt/media_rw/<UUID>/...` when present) speeds up scans dramatically while presenting clean `/sdcard/...` paths to the UI.
5. **D-State `/proc` Hangs & AMS Binder Buffer Exhaustion (`worker.sh:376-416`):**
   - Running `pidof` can block indefinitely if any unrelated process on the device is stuck in kernel uninterruptible sleep (`D`-state).
   - Running `am force-stop` ~100+ times in a batch can exhaust Android's ActivityManager binder transaction buffer. When quiescing apps in batch backups, prefer targeted UID process termination (`appId >= 10000` only — never kill UID `< 10000` like `system` UID 1000!) or bounded force-stop.
6. **Split APK Installation on Android 17:**
   - `pm install-multiple` fails on Android 17; always use the staged session API (`pm install-create -r -S <total_bytes>` -> `pm install-write` -> `pm install-commit`).

---

## 5. VD-KeyVault Runtime State & Configuration Contract

- **Module ID:** `vd_keyvault` (`/data/adb/modules/vd_keyvault`)
- **State directory:** `/data/adb/vdkv` (`0700`, owned `0:0`)
  - `/data/adb/vdkv/config` (`0600`, JSON)
  - `/data/adb/vdkv/jobs/<job_id>/` (`status.json`, `job.log`, `pid`, `boot_id`)
  - `/data/adb/vdkv/staging/` (atomic staging for `post-fs-data.d/99-vdkv-apply.sh`)
  - `/data/adb/vdkv/logs/`
  - `/data/adb/vdkv/cache/`
- **Default `/data/adb/vdkv/config` schema:**

```json
{
  "schema_version": 1,
  "backup_root": "/sdcard/Download/VDKeyVault",
  "favorites": [
    "/sdcard/Download/VDKeyVault",
    "/sdcard/Download/Hf"
  ],
  "compression": "zstd",
  "keep_snapshots": 5,
  "language": "auto",
  "theme": "auto"
}
```
