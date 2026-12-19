#!/system/bin/sh
# ==============================================================================
#  VD-KeyVault :: Unified JSON CLI Router (common/vdkv-ctl.sh)
#  Single non-blocking entrypoint invoked by KernelSU WebUI (webroot/api.js)
#  and CLI tools. Dispatches to:
#    - common/vdkv-storage.sh
#    - common/vdkv-backup.sh
#    - common/vdkv-jobs.sh
#    - common/vdkv-omk.sh
#    - common/vdkv-keyvault.sh
#  100% POSIX / Android mksh compatible, LF-only, isolated LD_LIBRARY_PATH.
# ==============================================================================

_ctl_self_dir=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
if [ -z "${VDKV_MODDIR:-}" ]; then
  if [ -n "${MODDIR:-}" ]; then
    VDKV_MODDIR="$MODDIR"
  else
    case "$_ctl_self_dir" in
      */common) VDKV_MODDIR="${_ctl_self_dir%/common}" ;;
      *)        VDKV_MODDIR="/data/adb/modules/vd_keyvault" ;;
    esac
  fi
fi

VDKV_COMMON_DIR="$VDKV_MODDIR/common"
[ -d "$VDKV_COMMON_DIR" ] || VDKV_COMMON_DIR="$_ctl_self_dir"
VDKV_BIN_DIR="${VDKV_BIN_DIR:-$VDKV_MODDIR/bin/arm64-v8a}"
VDKV_LIB_DIR="${VDKV_LIB_DIR:-$VDKV_BIN_DIR/lib}"
VDKV_STATE_DIR="${VDKV_STATE_DIR:-/data/adb/vdkv}"
VDKV_CACHE_DIR="${VDKV_CACHE_DIR:-$VDKV_STATE_DIR/cache}"
VDKV_POST_FS_SCRIPT="${VDKV_POST_FS_SCRIPT:-/data/adb/post-fs-data.d/99-vdkv-apply.sh}"

ctl_json_escape() {
  printf '%s' "$1" | awk '
    {
      gsub(/\\/, "\\\\")
      gsub(/"/, "\\\"")
      gsub(/\r/, "\\r")
      gsub(/\t/, "\\t")
      if (NR > 1) printf "\\n"
      printf "%s", $0
    }
  '
}

ctl_json_error() {
  printf '{"ok":false,"error":"%s","message":"%s"}\n' \
    "$(ctl_json_escape "$1")" "$(ctl_json_escape "$2")"
}

ctl_is_arm64() {
  case "$(uname -m 2>/dev/null)" in
    aarch64|arm64) return 0 ;;
    *) return 1 ;;
  esac
}

ctl_run_android() {
  if [ -x /system/bin/env ]; then
    /system/bin/env -u LD_LIBRARY_PATH -u LD_PRELOAD \
      PATH=/system/bin:/system_ext/bin:/vendor/bin:/product/bin "$@"
  else
    (
      unset LD_LIBRARY_PATH LD_PRELOAD
      PATH="/system/bin:/system_ext/bin:/vendor/bin:/product/bin:$PATH"
      "$@"
    )
  fi
}

ctl_decode_b64_to_file() {
  _b64="$1"
  _out="$2"
  # Validate base64 alphabet strictly (rejects injection/control chars)
  case "$_b64" in
    ""|*[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=]*)
      return 1
      ;;
  esac

  if command -v base64 >/dev/null 2>&1; then
    if printf '%s' "$_b64" | base64 -d > "$_out" 2>/dev/null && [ -s "$_out" ]; then
      return 0
    fi
  fi

  if ctl_is_arm64 && [ -x "$VDKV_BIN_DIR/openssl" ]; then
    if printf '%s' "$_b64" | LD_LIBRARY_PATH="$VDKV_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        "$VDKV_BIN_DIR/openssl" base64 -d -A > "$_out" 2>/dev/null && [ -s "$_out" ]; then
      return 0
    fi
  fi

  for _bb in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
    if [ -x "$_bb" ]; then
      if printf '%s' "$_b64" | "$_bb" base64 -d > "$_out" 2>/dev/null && [ -s "$_out" ]; then
        return 0
      fi
    fi
  done

  if command -v openssl >/dev/null 2>&1; then
    if printf '%s' "$_b64" | openssl base64 -d -A > "$_out" 2>/dev/null && [ -s "$_out" ]; then
      return 0
    fi
  fi

  return 1
}

ctl_mktemp_payload() {
  _dir="$VDKV_CACHE_DIR"
  mkdir -p "$_dir" 2>/dev/null || _dir="${TMPDIR:-/tmp}"
  [ -w "$_dir" ] || _dir="/tmp"
  _f="$_dir/vdkv_payload_$$_$(date +%s 2>/dev/null || echo 0).json"
  : > "$_f" 2>/dev/null || return 1
  chmod 0600 "$_f" 2>/dev/null || true
  printf '%s\n' "$_f"
}

ctl_require_script() {
  _sc="$VDKV_COMMON_DIR/$1"
  if [ ! -f "$_sc" ]; then
    ctl_json_error "missing_engine" "Required engine script not found: $1"
    return 1
  fi
  printf '%s\n' "$_sc"
}

ctl_ping() {
  _ver="v1.0.1"
  if [ -r "$VDKV_MODDIR/module.prop" ]; then
    _v=$(awk -F= '$1=="version"{sub(/^version=/,""); print; exit}' "$VDKV_MODDIR/module.prop" 2>/dev/null | tr -d '\r')
    [ -n "$_v" ] && _ver="$_v"
  fi
  _pending="false"
  [ -f "$VDKV_POST_FS_SCRIPT" ] && _pending="true"
  printf '{"ok":true,"version":"%s","moddir":"%s","pending_reboot":%s}\n' \
    "$(ctl_json_escape "$_ver")" "$(ctl_json_escape "$VDKV_MODDIR")" "$_pending"
}

ctl_resolve_backup_root() {
  _req="${1:-}"
  if [ -n "$_req" ]; then
    printf '%s\n' "$_req"
    return 0
  fi
  if [ -f "$VDKV_COMMON_DIR/vdkv-storage.sh" ]; then
    _r=$(sh "$VDKV_COMMON_DIR/vdkv-storage.sh" backup-root 2>/dev/null | head -n 1)
    if [ -n "$_r" ]; then
      printf '%s\n' "$_r"
      return 0
    fi
  fi
  printf '/sdcard/Download/VDKeyVault\n'
}

ctl_self_test() {
  _checks=""
  _all_ok="true"

  _add_chk() {
    _cn="$1"
    _cok="$2"
    _cdet="$3"
    [ "$_cok" = "true" ] || _all_ok="false"
    _item=$(printf '{"name":"%s","ok":%s,"detail":"%s"}' \
      "$(ctl_json_escape "$_cn")" "$_cok" "$(ctl_json_escape "$_cdet")")
    if [ -n "$_checks" ]; then
      _checks="${_checks},${_item}"
    else
      _checks="${_item}"
    fi
  }

  # 1. Check bundled arm64 binaries
  _bin_missing=""
  _bin_ok_cnt=0
  for _b in tar zstd gzip sqlite3 jq abx2xml xml2abx openssl; do
    if [ -x "$VDKV_BIN_DIR/$_b" ]; then
      _bin_ok_cnt=$((_bin_ok_cnt + 1))
    else
      _bin_missing="${_bin_missing}${_bin_missing:+, }$_b"
    fi
  done
  if [ -z "$_bin_missing" ]; then
    _add_chk "arm64 binaries (tar/zstd/gzip/sqlite3/jq/abx/openssl)" "true" "All ${_bin_ok_cnt}/8 binaries executable"
  else
    _add_chk "arm64 binaries" "false" "Missing or non-executable: ${_bin_missing}"
  fi

  # 2. Check bundled SQLite & jq execution (on arm64) or host fallback
  _sq_ok="false"
  _sq_ver=""
  if ctl_is_arm64 && [ -x "$VDKV_BIN_DIR/sqlite3" ]; then
    _sq_ver=$(LD_LIBRARY_PATH="$VDKV_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
      "$VDKV_BIN_DIR/sqlite3" --version 2>/dev/null | awk '{print $1; exit}')
    [ -n "$_sq_ver" ] && _sq_ok="true"
  elif command -v sqlite3 >/dev/null 2>&1; then
    _sq_ver=$(sqlite3 --version 2>/dev/null | awk '{print $1; exit}')
    [ -n "$_sq_ver" ] && _sq_ok="true"
  fi
  _add_chk "SQLite3 runtime" "$_sq_ok" "${_sq_ver:-unavailable}"

  # 3. Check engine scripts present
  _eng_missing=""
  for _s in vdkv-storage.sh vdkv-backup.sh vdkv-jobs.sh vdkv-omk.sh vdkv-keyvault.sh; do
    [ -f "$VDKV_COMMON_DIR/$_s" ] || _eng_missing="${_eng_missing}${_eng_missing:+, }$_s"
  done
  if [ -z "$_eng_missing" ]; then
    _add_chk "VD-KeyVault engine scripts" "true" "All 5 engine modules present"
  else
    _add_chk "VD-KeyVault engine scripts" "false" "Missing: ${_eng_missing}"
  fi

  # 4. Check active backup folder
  _broot=$(ctl_resolve_backup_root "")
  if [ -d "$_broot" ] && [ -w "$_broot" ]; then
    _add_chk "Active backup folder" "true" "$_broot (writable)"
  elif [ -d "$(dirname "$_broot")" ] && [ -w "$(dirname "$_broot")" ]; then
    _add_chk "Active backup folder" "true" "$_broot (parent writable, will be created on first backup)"
  else
    _add_chk "Active backup folder" "false" "$_broot (not writable or missing)"
  fi

  # 5. Check OhMyKeymint & GMS Shield via vdkv-omk.sh
  if [ -f "$VDKV_COMMON_DIR/vdkv-omk.sh" ]; then
    _ost=$(sh "$VDKV_COMMON_DIR/vdkv-omk.sh" status 2>/dev/null || true)
    case "$_ost" in
      *'"keymint_daemon_running":true'*)
        _add_chk "OhMyKeymint daemon" "true" "Running and ready"
        ;;
      *'"omk_installed":true'*)
        _add_chk "OhMyKeymint daemon" "false" "Installed but daemon not running"
        ;;
      *)
        _add_chk "OhMyKeymint daemon" "false" "Not installed (app data backup still works)"
        ;;
    esac
    case "$_ost" in
      *'"gms_shield_safe":true'*)
        _add_chk "EvoX PIF / TrickyStore GMS Shield" "true" "No protected GMS packages in OMK scoop"
        ;;
      *'"gms_shield_safe":false'*)
        _add_chk "EvoX PIF / TrickyStore GMS Shield" "false" "Warning: protected GMS package detected in OMK scoop!"
        ;;
    esac
    case "$_ost" in
      *'"vector_gms_safe":false'*)
        _add_chk "Vector (StrongBox Strip) Scope" "false" "Warning: protected GMS package detected in Vector scope!"
        ;;
      *'"vector_cli_available":true'*)
        case "$_ost" in
          *'"orphan_vector_scope":[]'*)
            _add_chk "Vector (StrongBox Strip) Scope" "true" "Independent per-app scope clean (0 GMS/orphan issues)"
            ;;
          *)
            _add_chk "Vector (StrongBox Strip) Scope" "false" "Orphan app(s) in Vector scope without OMK scoop — review in OMK Keys tab"
            ;;
        esac
        ;;
    esac
  fi

  # 6. Check Master OMK Vault sync against live config.toml
  if [ -f "$VDKV_COMMON_DIR/vdkv-keyvault.sh" ]; then
    _vst=$(sh "$VDKV_COMMON_DIR/vdkv-keyvault.sh" vault-status "$_broot" 2>/dev/null || true)
    case "$_vst" in
      *'"status":"synced"'*)
        _add_chk "OMK Master Vault Sync" "true" "Synced with live config.toml in $_broot/_omk_vault"
        ;;
      *'"status":"out_of_sync"'*)
        _add_chk "OMK Master Vault Sync" "false" "Stale _omk_vault/config.toml mismatch! Re-run Backup OMK Master Vault before Format Data"
        ;;
      *'"status":"missing_vault"'*)
        _add_chk "OMK Master Vault Sync" "true" "No _omk_vault in $_broot yet (back up Master Vault before Format Data)"
        ;;
    esac
  fi

  printf '{"ok":true,"passed":%s,"checks":[%s]}\n' "$_all_ok" "$_checks"
  return 0
}

ctl_reboot() {
  if [ "${VDKV_DRY_REBOOT:-0}" = "1" ]; then
    printf '{"ok":true,"rebooting":true,"dry_run":true}\n'
    return 0
  fi
  # Detach reboot briefly so KernelSU WebUI receives the JSON response cleanly
  if command -v setsid >/dev/null 2>&1; then
    setsid sh -c 'sleep 1; /system/bin/env -u LD_LIBRARY_PATH -u LD_PRELOAD PATH=/system/bin:/system_ext/bin:/vendor/bin:/product/bin /system/bin/svc power reboot || /system/bin/reboot' </dev/null >/dev/null 2>&1 &
  else
    (sleep 1; ctl_run_android /system/bin/svc power reboot || /system/bin/reboot) </dev/null >/dev/null 2>&1 &
  fi
  printf '{"ok":true,"rebooting":true}\n'
  return 0
}

ctl_dispatch_payload_cmd() {
  _script_name="$1"
  _subcmd="$2"
  _mode="$3" # "file_arg" or "json_flag"
  shift 3

  _sc=$(ctl_require_script "$_script_name") || return 1

  if [ "${1:-}" = "--payload-b64" ]; then
    shift
    _b64="${1:-}"
    if [ -z "$_b64" ]; then
      ctl_json_error "missing_payload" "Missing base64 payload argument"
      return 1
    fi
    _tmp=$(ctl_mktemp_payload) || {
      ctl_json_error "tmp_failed" "Unable to create temporary payload file"
      return 1
    }
    if ! ctl_decode_b64_to_file "$_b64" "$_tmp"; then
      rm -f "$_tmp" 2>/dev/null || true
      ctl_json_error "invalid_payload_b64" "Failed to decode base64 JSON payload"
      return 1
    fi
    if [ "$_mode" = "json_flag" ]; then
      sh "$_sc" "$_subcmd" --json-file "$_tmp"
      _rc=$?
    else
      sh "$_sc" "$_subcmd" "$_tmp"
      _rc=$?
    fi
    rm -f "$_tmp" 2>/dev/null || true
    return $_rc
  fi

  sh "$_sc" "$_subcmd" "$@"
}

# --- Main Router --------------------------------------------------------------
_action="${1:-}"
[ -n "$_action" ] && shift

case "$_action" in
  ping|health)
    ctl_ping
    ;;
  config-get|config_get)
    _sc=$(ctl_require_script "vdkv-storage.sh") || exit 1
    sh "$_sc" config-get "$@"
    ;;
  config-set|config_set)
    ctl_dispatch_payload_cmd "vdkv-storage.sh" "config-set" "json_flag" "$@"
    ;;
  favorites-add|add-favorite)
    _sc=$(ctl_require_script "vdkv-storage.sh") || exit 1
    sh "$_sc" favorites-add "$@"
    ;;
  favorites-remove|remove-favorite)
    _sc=$(ctl_require_script "vdkv-storage.sh") || exit 1
    sh "$_sc" favorites-remove "$@"
    ;;
  browse-dir|browse_dir|browse)
    _sc=$(ctl_require_script "vdkv-storage.sh") || exit 1
    sh "$_sc" browse-dir "$@"
    ;;
  scan-backups|scan_backups|scan)
    _sc=$(ctl_require_script "vdkv-storage.sh") || exit 1
    sh "$_sc" scan-backups "$@"
    ;;
  list-apps|list_apps)
    _sc=$(ctl_require_script "vdkv-backup.sh") || exit 1
    sh "$_sc" list-apps "$@"
    ;;
  backup-app|backup_app)
    _sc=$(ctl_require_script "vdkv-backup.sh") || exit 1
    sh "$_sc" backup-app "$@"
    ;;
  restore-app|restore_app)
    _sc=$(ctl_require_script "vdkv-backup.sh") || exit 1
    sh "$_sc" restore-app "$@"
    ;;
  delete-snapshot|delete_snapshot)
    _sc=$(ctl_require_script "vdkv-backup.sh") || exit 1
    sh "$_sc" delete-snapshot "$@"
    ;;
  verify-snapshot|verify_snapshot)
    _sc=$(ctl_require_script "vdkv-backup.sh") || exit 1
    sh "$_sc" verify-snapshot "$@"
    ;;
  clear-app-data|clear_app_data)
    _sc=$(ctl_require_script "vdkv-backup.sh") || exit 1
    sh "$_sc" clear-app-data "$@"
    ;;
  job-start-backup|job_start_backup)
    ctl_dispatch_payload_cmd "vdkv-jobs.sh" "job-start-backup" "file_arg" "$@"
    ;;
  job-start-restore|job_start_restore)
    ctl_dispatch_payload_cmd "vdkv-jobs.sh" "job-start-restore" "file_arg" "$@"
    ;;
  job-status|job_status)
    _sc=$(ctl_require_script "vdkv-jobs.sh") || exit 1
    sh "$_sc" job-status "$@"
    ;;
  job-list|job_list)
    _sc=$(ctl_require_script "vdkv-jobs.sh") || exit 1
    sh "$_sc" job-list "$@"
    ;;
  job-cancel|job_cancel)
    _sc=$(ctl_require_script "vdkv-jobs.sh") || exit 1
    sh "$_sc" job-cancel "$@"
    ;;
  omk-status|omk_status)
    _sc=$(ctl_require_script "vdkv-omk.sh") || exit 1
    sh "$_sc" status "$@"
    ;;
  omk-list|omk_list)
    _sc=$(ctl_require_script "vdkv-omk.sh") || exit 1
    sh "$_sc" list "$@"
    ;;
  omk-add|omk_add)
    _sc=$(ctl_require_script "vdkv-omk.sh") || exit 1
    sh "$_sc" add "$@"
    ;;
  omk-remove|omk_remove)
    _sc=$(ctl_require_script "vdkv-omk.sh") || exit 1
    sh "$_sc" remove "$@"
    ;;
  vector-add|vector_add)
    _sc=$(ctl_require_script "vdkv-omk.sh") || exit 1
    sh "$_sc" vector-add "$@"
    ;;
  vector-remove|vector_remove|vector-rm)
    _sc=$(ctl_require_script "vdkv-omk.sh") || exit 1
    sh "$_sc" vector-remove "$@"
    ;;
  vector-list|vector_list)
    _sc=$(ctl_require_script "vdkv-omk.sh") || exit 1
    sh "$_sc" vector-list "$@"
    ;;
  omk-reload|omk_reload)
    _sc=$(ctl_require_script "vdkv-omk.sh") || exit 1
    sh "$_sc" reload "$@"
    ;;
  omk-inspect|omk_inspect)
    _sc=$(ctl_require_script "vdkv-omk.sh") || exit 1
    sh "$_sc" inspect "$@"
    ;;
  omk-batch-status|omk_batch_status)
    _sc=$(ctl_require_script "vdkv-omk.sh") || exit 1
    sh "$_sc" batch-status "$@"
    ;;
  omk-batch-tsv|omk_batch_tsv)
    _sc=$(ctl_require_script "vdkv-omk.sh") || exit 1
    sh "$_sc" batch-tsv "$@"
    ;;
  vault-backup|backup-vault)
    _sc=$(ctl_require_script "vdkv-keyvault.sh") || exit 1
    case "${1:-}" in
      ""|-*) _root=$(ctl_resolve_backup_root "") ;;
      *)     _root="$1"; shift ;;
    esac
    sh "$_sc" backup-vault "$_root" "$@"
    ;;
  vault-restore|restore-vault)
    _sc=$(ctl_require_script "vdkv-keyvault.sh") || exit 1
    case "${1:-}" in
      ""|-*) _root=$(ctl_resolve_backup_root "") ;;
      *)     _root="$1"; shift ;;
    esac
    sh "$_sc" restore-vault "$_root" "$@"
    ;;
  vault-status|vault_status)
    _sc=$(ctl_require_script "vdkv-keyvault.sh") || exit 1
    case "${1:-}" in
      ""|-*) _root=$(ctl_resolve_backup_root "") ;;
      *)     _root="$1"; shift ;;
    esac
    sh "$_sc" vault-status "$_root" "$@"
    ;;
  staging-status|clear-staging)
    _sc=$(ctl_require_script "vdkv-keyvault.sh") || exit 1
    sh "$_sc" "$_action" "$@"
    ;;
  self-test|selftest|diagnostics)
    ctl_self_test
    ;;
  reboot)
    ctl_reboot
    ;;
  *)
    ctl_json_error "unknown_command" "Unknown vdkv-ctl.sh action: ${_action:-<empty>}"
    exit 1
    ;;
esac
