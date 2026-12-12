#!/system/bin/sh
# ==============================================================================
#  VD-KeyVault :: Boot Service (service.sh)
#  Author: Akramx15
#  Credits: upstream VD171/VD-Backup & qwq233/OhMyKeymint
# ==============================================================================
# Lightweight, one-shot boot initializer. Runs NO background polling daemon,
# NO auto-updater, and NO recursive /sdcard ownership sweeps.

_d="${0%/*}"; [ "$_d" = "$0" ] && _d="."
MODDIR="$(cd "$_d" 2>/dev/null && pwd || echo "$_d")"

STATE_DIR=/data/adb/vdkv
JOBS_DIR="$STATE_DIR/jobs"
STAGING_DIR="$STATE_DIR/staging"
LOGS_DIR="$STATE_DIR/logs"
CACHE_DIR="$STATE_DIR/cache"
POSTFS_HOOK=/data/adb/post-fs-data.d/99-vdkv-apply.sh

BIN_DIR="$MODDIR/bin/arm64-v8a"
JQ_BIN="$BIN_DIR/jq"
BOOT_ID="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"

# Wait for Android framework boot completion (bounded to avoid infinite spin).
_wait=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$_wait" -lt 120 ]; do
  sleep 2
  _wait=$((_wait + 1))
done

# 1. Ensure state directories exist with strict root-only permissions.
mkdir -p "$JOBS_DIR" "$STAGING_DIR" "$LOGS_DIR" "$CACHE_DIR" 2>/dev/null
chmod 0700 "$STATE_DIR" "$JOBS_DIR" "$STAGING_DIR" "$LOGS_DIR" "$CACHE_DIR" 2>/dev/null

# Ensure default config exists even if state dir was wiped manually.
if [ ! -f "$STATE_DIR/config" ]; then
  cat > "$STATE_DIR/config" <<'EOF'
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
EOF
  chmod 0600 "$STATE_DIR/config" 2>/dev/null
fi

# 2. Clean stale locks left behind by crashes or reboots.
for _lk in "$STATE_DIR"/*.lock "$JOBS_DIR"/*.lock "$JOBS_DIR"/*/*.lock; do
  [ -e "$_lk" ] || continue
  rm -rf "$_lk" 2>/dev/null
done

# 3. Reconcile any orphaned jobs from a prior boot (or dead PID).
_now="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "")"
for _jdir in "$JOBS_DIR"/*; do
  [ -d "$_jdir" ] || continue
  _st="$_jdir/status.json"
  _pf="$_jdir/pid"
  _bf="$_jdir/boot_id"

  _is_active=0
  if [ -f "$_st" ]; then
    if grep -qE '"state"[[:space:]]*:[[:space:]]*"(running|queued)"' "$_st" 2>/dev/null; then
      _is_active=1
    fi
  fi

  if [ "$_is_active" = "1" ]; then
    _alive=0
    if [ -f "$_pf" ] && [ -f "$_bf" ] && [ -n "$BOOT_ID" ] && [ "$(cat "$_bf" 2>/dev/null)" = "$BOOT_ID" ]; then
      _pid="$(cat "$_pf" 2>/dev/null)"
      case "$_pid" in
        ''|*[!0-9]*) _alive=0 ;;
        *) kill -0 "$_pid" 2>/dev/null && _alive=1 ;;
      esac
    fi

    if [ "$_alive" = "0" ]; then
      rm -f "$_pf" 2>/dev/null
      _tmp="$_st.tmp.$$"
      if [ -x "$JQ_BIN" ] && LD_LIBRARY_PATH="$BIN_DIR/lib" "$JQ_BIN" -c \
         --arg ts "$_now" \
         '.state="failed" | .error=(if (.error // "") == "" then "interrupted by reboot" else .error end) | .updated_at=$ts' \
         "$_st" > "$_tmp" 2>/dev/null && [ -s "$_tmp" ]; then
        mv -f "$_tmp" "$_st" 2>/dev/null
      else
        rm -f "$_tmp" 2>/dev/null
        sed -e 's/"state"[[:space:]]*:[[:space:]]*"running"/"state":"failed"/' \
            -e 's/"state"[[:space:]]*:[[:space:]]*"queued"/"state":"failed"/' \
            "$_st" > "$_tmp" 2>/dev/null && [ -s "$_tmp" ] && mv -f "$_tmp" "$_st" 2>/dev/null
        rm -f "$_tmp" 2>/dev/null
      fi
    fi
  else
    # Finished job with stray pid file: drop pid file.
    [ -f "$_pf" ] && rm -f "$_pf" 2>/dev/null
  fi
done

# 4. Safe staging cleanup: ONLY clean staging if no pending post-fs-data apply hook exists.
if [ ! -f "$POSTFS_HOOK" ]; then
  rm -rf "$STAGING_DIR"/* 2>/dev/null
fi

# 5. Lightweight retention: keep newest 50 finished jobs and prune stale cache/logs.
_count=0
ls -1dt "$JOBS_DIR"/*/ 2>/dev/null | while IFS= read -r _jd; do
  _jd="${_jd%/}"
  [ -d "$_jd" ] || continue
  if [ -f "$_jd/status.json" ] && grep -qE '"state"[[:space:]]*:[[:space:]]*"(running|queued)"' "$_jd/status.json" 2>/dev/null; then
    continue
  fi
  _count=$((_count + 1))
  if [ "$_count" -gt 50 ]; then
    rm -rf "$_jd" 2>/dev/null
  fi
done

find "$CACHE_DIR" -maxdepth 1 -type f -mtime +7 -exec rm -f {} + 2>/dev/null

if [ -f "$LOGS_DIR/vdkv.log" ]; then
  _lines="$(wc -l < "$LOGS_DIR/vdkv.log" 2>/dev/null)"
  case "$_lines" in ''|*[!0-9]*) _lines=0 ;; esac
  if [ "$_lines" -gt 2000 ]; then
    tail -n 2000 "$LOGS_DIR/vdkv.log" > "$LOGS_DIR/vdkv.log.tmp" 2>/dev/null \
      && mv -f "$LOGS_DIR/vdkv.log.tmp" "$LOGS_DIR/vdkv.log" 2>/dev/null
  fi
fi

# Stamp boot readiness marker for diagnostics.
printf '%s\n' "${BOOT_ID:-unknown}" > "$STATE_DIR/.last_boot" 2>/dev/null
exit 0
