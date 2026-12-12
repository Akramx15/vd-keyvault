#!/system/bin/sh
# ==============================================================================
#  VD-KeyVault :: Module Uninstaller (uninstall.sh)
#  Author: Akramx15
#  Credits: upstream VD171/VD-Backup & qwq233/OhMyKeymint
# ==============================================================================
# Safety Policy:
# - PRESERVES all user backups under /sdcard, /data/media, /storage, and any
#   custom backup directory (including VDKeyVault and Neo Backup folders).
# - PRESERVES OhMyKeymint (/data/misc/keystore/omk, /data/adb/omk) and
#   PortableKeystore so existing apps remain untouched.
# - Removes ONLY VD-KeyVault runtime state (/data/adb/vdkv) and pending
#   one-shot post-fs-data hook (/data/adb/post-fs-data.d/99-vdkv-apply.sh).

STATE_DIR=/data/adb/vdkv
JOBS_DIR="$STATE_DIR/jobs"
POSTFS_HOOK=/data/adb/post-fs-data.d/99-vdkv-apply.sh
BOOT_ID="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"

# 1. Gracefully terminate any VD-KeyVault background jobs from this boot.
if [ -d "$JOBS_DIR" ]; then
  for _pf in "$JOBS_DIR"/*/pid; do
    [ -f "$_pf" ] || continue
    _jdir="${_pf%/pid}"
    _bf="$_jdir/boot_id"
    _pid="$(cat "$_pf" 2>/dev/null)"
    case "$_pid" in ''|*[!0-9]*) continue ;; esac
    # Only signal PIDs verified to belong to this boot and referencing vdkv.
    if [ -f "$_bf" ] && [ -n "$BOOT_ID" ] && [ "$(cat "$_bf" 2>/dev/null)" != "$BOOT_ID" ]; then
      continue
    fi
    if [ -r "/proc/$_pid/cmdline" ]; then
      _cmd="$(tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null)"
      case "$_cmd" in
        *vdkv*)
          kill -TERM -"$_pid" 2>/dev/null || kill -TERM "$_pid" 2>/dev/null
          ;;
      esac
    fi
  done
fi

# 2. Remove pending one-shot post-fs-data apply hook (prevents orphaned boot action).
rm -f "$POSTFS_HOOK" 2>/dev/null

# 3. Remove VD-KeyVault module state (never touches /sdcard backups or OhMyKeymint).
rm -rf "$STATE_DIR" 2>/dev/null

exit 0
