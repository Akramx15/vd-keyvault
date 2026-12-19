#!/system/bin/sh
# VD-KeyVault — On-Device Portable Keystore + OMK Vault + AccountManager + SSAID Engine
# 100% POSIX / Android mksh + sqlite3 + abx2xml/xml2abx (zero Python dependency on Android).
# Implements all Android 14-17 cross-format fixes proven live across Format Data:
#   - Cross-format boot_level_key + USER_SUPER_KEY seeding from _omk_vault/omk_system_keys.sqlite
#   - Dynamic-schema Keystore2 UID remap with 62-bit random keyentry.id & auto-inc blobmetadata.id
#   - AccountManager CE/DE aligned _id merge + grants.uid remap
#   - Android 15-17 SSAID ABX binary XML dual-root (<settings> + <namespaceHashes />) preservation
#   - Atomic one-shot KernelSU post-fs-data.d apply script with timestamped rollback

# Load shared helpers & env from vdkv-omk.sh (library mode)
if [ -z "${VDKV_OMK_SOURCED:-}" ]; then
  _kv_self_dir=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
  _kv_omk_lib=""
  if [ -r "${_kv_self_dir}/vdkv-omk.sh" ]; then
    _kv_omk_lib="${_kv_self_dir}/vdkv-omk.sh"
  elif [ -n "${VDKV_MODDIR:-}" ] && [ -r "${VDKV_MODDIR}/common/vdkv-omk.sh" ]; then
    _kv_omk_lib="${VDKV_MODDIR}/common/vdkv-omk.sh"
  elif [ -r "/data/adb/modules/vd_keyvault/common/vdkv-omk.sh" ]; then
    _kv_omk_lib="/data/adb/modules/vd_keyvault/common/vdkv-omk.sh"
  fi
  if [ -n "$_kv_omk_lib" ]; then
    VDKV_OMK_LIB_ONLY=1
    . "$_kv_omk_lib"
    VDKV_OMK_SOURCED=1
  fi
fi

# --- Path & Value Safety Helpers ---
kv_validate_safe_path() {
  _path="$1"
  [ -n "$_path" ] || return 1
  case "$_path" in
    *".."*|*"
"*|*"'"*|*'"'*|*";"*|*"|"*) return 1 ;;
    *) return 0 ;;
  esac
}

kv_validate_ssaid() {
  _v="$1"
  [ -n "$_v" ] || return 1
  case "$_v" in
    *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-]*) return 1 ;;
    *) return 0 ;;
  esac
}

kv_utc_now() {
  date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '1970-01-01T00:00:00Z'
}

kv_infer_backup_root() {
  _snap="$1"
  _explicit="${2:-}"
  if [ -n "$_explicit" ]; then
    printf '%s\n' "$_explicit"
    return 0
  fi
  # Layout: <backup_root>/<pkg>/<snap_id>
  dirname -- "$(dirname -- "$_snap")"
}

# Read simple JSON integer or string field from a small metadata JSON file (no jq required)
kv_read_json_uint() {
  _file="$1"
  _key="$2"
  [ -r "$_file" ] || return 1
  _val=$(awk -v k="\"$_key\"" '
    {
      idx = index($0, k)
      if (idx > 0) {
        rest = substr($0, idx + length(k))
        if (match(rest, /^[ \t]*:[ \t]*[0-9]+/)) {
          m = substr(rest, RSTART, RLENGTH)
          sub(/^[ \t]*:[ \t]*/, "", m)
          print m
          exit 0
        }
      }
    }
  ' "$_file" 2>/dev/null)
  vdkv_validate_uint "$_val" || return 1
  printf '%s\n' "$_val"
}

kv_read_json_str() {
  _file="$1"
  _key="$2"
  [ -r "$_file" ] || return 1
  awk -v k="\"$_key\"" '
    {
      idx = index($0, k)
      if (idx > 0) {
        rest = substr($0, idx + length(k))
        if (match(rest, /^[ \t]*:[ \t]*"[^"]*"/)) {
          m = substr(rest, RSTART, RLENGTH)
          sub(/^[ \t]*:[ \t]*"/, "", m)
          sub(/"$/, "", m)
          print m
          exit 0
        }
      }
    }
  ' "$_file" 2>/dev/null
}

kv_resolve_old_uid() {
  _snap="$1"
  _explicit="${2:-}"
  if vdkv_validate_uint "$_explicit"; then
    printf '%s\n' "$_explicit"
    return 0
  fi
  for _mf in "$_snap/omk_meta.json" "$_snap/accounts_meta.json" "$_snap/ssaid.json" "$_snap/manifest.json"; do
    if [ -r "$_mf" ]; then
      _u=$(kv_read_json_uint "$_mf" "old_uid" 2>/dev/null || kv_read_json_uint "$_mf" "uid" 2>/dev/null || true)
      if vdkv_validate_uint "$_u"; then
        printf '%s\n' "$_u"
        return 0
      fi
    fi
  done
  return 1
}

kv_sqlite_table_exists() {
  _db="$1"
  _tbl="$2"
  _r=$(vdkv_sqlite3 "$_db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='${_tbl}';" 2>/dev/null)
  [ "$_r" = "1" ]
}

kv_sqlite_common_cols() {
  _db1="$1"
  _db2="$2"
  _tbl="$3"
  _omit="${4:-}"
  _c1=$(vdkv_sqlite3 "$_db1" "PRAGMA table_info(${_tbl});" 2>/dev/null | awk -F'|' '{print $2}')
  _c2=$(vdkv_sqlite3 "$_db2" "PRAGMA table_info(${_tbl});" 2>/dev/null | awk -F'|' '{print $2}')
  [ -n "$_c1" ] && [ -n "$_c2" ] || return 0
  awk -v c2_str="$_c2" -v omit="$_omit" '
    BEGIN {
      n = split(c2_str, arr, /\n/)
      for (i = 1; i <= n; i++) if (arr[i] != "") has2[arr[i]] = 1
    }
    NF > 0 {
      col = $1
      gsub(/\r/, "", col)
      if (col != "" && col != omit && (col in has2)) print col
    }
  ' <<EOF
$_c1
EOF
}

# =============================================================================
# 1. Master OhMyKeymint Vault Backup & Restore (Cross-Format boot_level_key Fix)
# =============================================================================

kv_backup_vault() {
  _root="$1"
  if ! kv_validate_safe_path "$_root"; then
    printf '{"ok":false,"error":"invalid_backup_root"}\n'
    return 1
  fi

  _vault="${_root}/_omk_vault"
  mkdir -p "$_vault" || {
    printf '{"ok":false,"error":"mkdir_vault_failed","vault_dir":"%s"}\n' "$(vdkv_json_escape "$_vault")"
    return 1
  }

  _files=""
  for _fn in config.toml injector.toml keybox.xml; do
    if [ -f "$VDKV_OMK_DIR/$_fn" ]; then
      cp -f "$VDKV_OMK_DIR/$_fn" "$_vault/$_fn" || {
        printf '{"ok":false,"error":"copy_failed","file":"%s"}\n' "$_fn"
        return 1
      }
      _files="${_files}${_files:+
}${_fn}"
    fi
  done

  if [ -f "$VDKV_OMK_DATA_DIR/keymint.dat" ]; then
    cp -f "$VDKV_OMK_DATA_DIR/keymint.dat" "$_vault/keymint.dat" || {
      printf '{"ok":false,"error":"copy_failed","file":"keymint.dat"}\n'
      return 1
    }
    _files="${_files}${_files:+
}keymint.dat"
  fi

  _cfg_hash=""
  if [ -f "$_vault/config.toml" ]; then
    _cfg_hash=$(vdkv_sha256 "$_vault/config.toml" 2>/dev/null || true)
  fi

  _sys_key_cnt=0
  if [ -f "$VDKV_OMK_KEYMASTER_DB" ]; then
    _td=$(vdkv_mktemp_dir "vdkv_vault") || {
      printf '{"ok":false,"error":"temp_dir_failed"}\n'
      return 1
    }
    _sys_db="$_td/omk_system_keys.sqlite"
    if vdkv_sqlite_snapshot "$VDKV_OMK_KEYMASTER_DB" "$_sys_db"; then
      if kv_sqlite_table_exists "$_sys_db" "keyentry"; then
        _sql="$_td/strip_apps.sql"
        {
          printf 'BEGIN IMMEDIATE;\n'
          if kv_sqlite_table_exists "$_sys_db" "blobentry"; then
            if kv_sqlite_table_exists "$_sys_db" "blobmetadata"; then
              printf 'DELETE FROM blobmetadata WHERE blobentryid IN (SELECT id FROM blobentry WHERE keyentryid IN (SELECT id FROM keyentry WHERE namespace >= 10000));\n'
            fi
            printf 'DELETE FROM blobentry WHERE keyentryid IN (SELECT id FROM keyentry WHERE namespace >= 10000);\n'
          fi
          for _t in keyparameter keymetadata grant; do
            if kv_sqlite_table_exists "$_sys_db" "$_t"; then
              printf 'DELETE FROM "%s" WHERE keyentryid IN (SELECT id FROM keyentry WHERE namespace >= 10000);\n' "$_t"
            fi
          done
          printf 'DELETE FROM keyentry WHERE namespace >= 10000;\n'
          printf 'COMMIT;\nVACUUM;\nPRAGMA integrity_check;\n'
        } > "$_sql"

        _chk=$(vdkv_sqlite3 "$_sys_db" < "$_sql" 2>/dev/null | tr -d '\r' | tail -n 1)
        if [ "$_chk" != "ok" ]; then
          rm -rf "$_td"
          printf '{"ok":false,"error":"vault_system_keys_integrity_failed","detail":"%s"}\n' "$(vdkv_json_escape "$_chk")"
          return 1
        fi
        _cnt=$(vdkv_sqlite3 "$_sys_db" "SELECT COUNT(*) FROM keyentry WHERE namespace < 10000;" 2>/dev/null | tr -d '\r')
        vdkv_validate_uint "$_cnt" && _sys_key_cnt="$_cnt"
        cp -f "$_sys_db" "$_vault/omk_system_keys.sqlite.tmp" && mv -f "$_vault/omk_system_keys.sqlite.tmp" "$_vault/omk_system_keys.sqlite"
        _files="${_files}${_files:+
}omk_system_keys.sqlite"
      fi
    fi
    rm -rf "$_td"
  fi

  _vec_lines=""
  if [ -x "$VDKV_VECTOR_CLI" ]; then
    _vec_lines=$(omk_vector_list_scope)
    printf '%s\n' "$_vec_lines" | awk 'NF > 0 { print }' > "$_vault/vector_scope.txt.tmp" && \
      mv -f "$_vault/vector_scope.txt.tmp" "$_vault/vector_scope.txt"
    _files="${_files}${_files:+
}vector_scope.txt"
  fi
  _vec_json=$(printf '%s\n' "$_vec_lines" | vdkv_json_string_array_from_lines)

  _files_json=$(printf '%s\n' "$_files" | vdkv_json_string_array_from_lines)
  _now=$(kv_utc_now)
  cat > "$_vault/vault_meta.json.tmp" <<EOF
{
  "created_utc": "$_now",
  "config_sha256": "$(vdkv_json_escape "$_cfg_hash")",
  "system_key_count": $_sys_key_cnt,
  "vector_scope": $_vec_json,
  "files": $_files_json
}
EOF
  mv -f "$_vault/vault_meta.json.tmp" "$_vault/vault_meta.json"

  printf '{"ok":true,"vault_dir":"%s","config_sha256":"%s","system_key_count":%s,"vector_scope":%s,"files":%s}\n' \
    "$(vdkv_json_escape "$_vault")" "$(vdkv_json_escape "$_cfg_hash")" "$_sys_key_cnt" "$_vec_json" "$_files_json"
  return 0
}

kv_vault_status() {
  _root="${1:-}"
  if ! kv_validate_safe_path "$_root"; then
    printf '{"ok":false,"error":"invalid_backup_root"}\n'
    return 1
  fi

  _vault="${_root}/_omk_vault"
  _omk_inst="false"
  if [ -f "$VDKV_OMK_DIR/config.toml" ] || [ -d "$VDKV_OMK_MOD_DIR" ]; then
    _omk_inst="true"
  fi

  _live_sha=""
  if [ -f "$VDKV_OMK_DIR/config.toml" ]; then
    _live_sha=$(vdkv_sha256 "$VDKV_OMK_DIR/config.toml" 2>/dev/null || true)
  fi

  _exists="false"
  _vault_sha=""
  _created=""
  _sys_cnt=0
  _has_sys="false"
  _has_vec="false"
  _vec_cnt=0

  if [ -d "$_vault" ] && { [ -f "$_vault/config.toml" ] || [ -f "$_vault/vault_meta.json" ]; }; then
    _exists="true"
    if [ -f "$_vault/config.toml" ]; then
      _vault_sha=$(vdkv_sha256 "$_vault/config.toml" 2>/dev/null || true)
    fi
    if [ -f "$_vault/vault_meta.json" ]; then
      _created=$(kv_read_json_str "$_vault/vault_meta.json" "created_utc" 2>/dev/null || true)
      _sc=$(kv_read_json_uint "$_vault/vault_meta.json" "system_key_count" 2>/dev/null || printf '0')
      vdkv_validate_uint "$_sc" && _sys_cnt="$_sc"
      [ -z "$_vault_sha" ] && _vault_sha=$(kv_read_json_str "$_vault/vault_meta.json" "config_sha256" 2>/dev/null || true)
    fi
    [ -f "$_vault/omk_system_keys.sqlite" ] && _has_sys="true"
    if [ -f "$_vault/vector_scope.txt" ]; then
      _has_vec="true"
      _vec_cnt=$(awk 'NF > 0 { c++ } END { print c + 0 }' "$_vault/vector_scope.txt" 2>/dev/null || printf '0')
    fi
  fi

  _in_sync="false"
  _status="missing_vault"
  if [ "$_omk_inst" != "true" ] && [ -z "$_live_sha" ]; then
    _status="omk_missing"
  elif [ "$_exists" != "true" ]; then
    _status="missing_vault"
  elif [ -n "$_live_sha" ] && [ -n "$_vault_sha" ] && [ "$_live_sha" = "$_vault_sha" ]; then
    _in_sync="true"
    _status="synced"
  else
    _status="out_of_sync"
  fi

  printf '{"ok":true,"vault_dir":"%s","exists":%s,"omk_installed":%s,"in_sync":%s,"status":"%s","created_utc":"%s","system_key_count":%s,"vault_config_sha256":"%s","live_config_sha256":"%s","has_system_keys":%s,"has_vector_scope":%s,"vector_scope_count":%s}\n' \
    "$(vdkv_json_escape "$_vault")" "$_exists" "$_omk_inst" "$_in_sync" "$_status" \
    "$(vdkv_json_escape "$_created")" "$_sys_cnt" \
    "$(vdkv_json_escape "$_vault_sha")" "$(vdkv_json_escape "$_live_sha")" \
    "$_has_sys" "$_has_vec" "$_vec_cnt"
  return 0
}

# Detect if live OMK config.toml differs from vault config.toml (cross-format / fresh ROM!)
kv_is_cross_format() {
  _vault="$1"
  [ -f "$_vault/config.toml" ] || return 1
  if [ ! -f "$VDKV_OMK_DIR/config.toml" ]; then
    return 0
  fi
  if [ -f "$VDKV_STAGING_DIR/.omk_cross_format" ]; then
    return 0
  fi
  _h_live=$(vdkv_sha256 "$VDKV_OMK_DIR/config.toml" 2>/dev/null || true)
  _h_bak=$(vdkv_sha256 "$_vault/config.toml" 2>/dev/null || true)
  [ -n "$_h_bak" ] && [ "$_h_live" != "$_h_bak" ]
}

kv_restore_omk_files_from_vault() {
  _vault="$1"
  _include_injector="${2:-1}"
  mkdir -p "$VDKV_OMK_DIR" "$VDKV_OMK_DATA_DIR" || return 1
  vdkv_apply_perms "1017:1017" "0770" "u:object_r:keystore_data_file:s0" "$VDKV_OMK_DIR"
  vdkv_apply_perms "1017:1017" "0770" "u:object_r:keystore_data_file:s0" "$VDKV_OMK_DATA_DIR"

  _restored=""
  if [ -f "$_vault/config.toml" ]; then
    cp -f "$_vault/config.toml" "$VDKV_OMK_DIR/config.toml" || return 1
    vdkv_apply_perms "1017:1017" "0660" "u:object_r:keystore_data_file:s0" "$VDKV_OMK_DIR/config.toml"
    _restored="${_restored}${_restored:+
}config.toml"
  fi
  if [ "$_include_injector" = "1" ] && [ -f "$_vault/injector.toml" ]; then
    cp -f "$_vault/injector.toml" "$VDKV_OMK_DIR/injector.toml" || return 1
    vdkv_apply_perms "1017:1017" "0600" "u:object_r:keystore_data_file:s0" "$VDKV_OMK_DIR/injector.toml"
    _restored="${_restored}${_restored:+
}injector.toml"
  fi
  if [ -f "$_vault/keybox.xml" ]; then
    cp -f "$_vault/keybox.xml" "$VDKV_OMK_DIR/keybox.xml" || return 1
    vdkv_apply_perms "1017:1017" "0600" "u:object_r:keystore_data_file:s0" "$VDKV_OMK_DIR/keybox.xml"
    _restored="${_restored}${_restored:+
}keybox.xml"
  fi
  if [ -f "$_vault/keymint.dat" ]; then
    cp -f "$_vault/keymint.dat" "$VDKV_OMK_DATA_DIR/keymint.dat" || return 1
    vdkv_apply_perms "1017:1017" "0600" "u:object_r:keystore_data_file:s0" "$VDKV_OMK_DATA_DIR/keymint.dat"
    _restored="${_restored}${_restored:+
}keymint.dat"
  fi
  rm -f "$VDKV_OMK_DIR/crash_count" 2>/dev/null || true
  printf '%s' "$_restored"
  return 0
}

kv_restore_vault() {
  _root=""
  _force_seed=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --force-seed) _force_seed=1 ;;
      *) [ -z "$_root" ] && _root="$1" ;;
    esac
    shift
  done

  if ! kv_validate_safe_path "$_root"; then
    printf '{"ok":false,"error":"invalid_backup_root"}\n'
    return 1
  fi
  _vault="${_root}/_omk_vault"
  if [ ! -d "$_vault" ]; then
    printf '{"ok":false,"error":"vault_not_found","vault_dir":"%s"}\n' "$(vdkv_json_escape "$_vault")"
    return 1
  fi

  _cross="false"
  if kv_is_cross_format "$_vault"; then
    _cross="true"
  fi

  _restored=$(kv_restore_omk_files_from_vault "$_vault" 1) || {
    printf '{"ok":false,"error":"restore_vault_files_failed"}\n'
    return 1
  }

  _needs_reboot="false"
  if [ "$_cross" = "true" ] || [ "$_force_seed" -eq 1 ] || [ ! -f "$VDKV_OMK_KEYMASTER_DB" ]; then
    if [ -f "$_vault/omk_system_keys.sqlite" ]; then
      _chk=$(vdkv_sqlite3 "$_vault/omk_system_keys.sqlite" "PRAGMA integrity_check;" 2>/dev/null | tr -d '\r' | tail -n 1)
      if [ "$_chk" != "ok" ]; then
        printf '{"ok":false,"error":"corrupt_vault_system_keys","detail":"%s"}\n' "$(vdkv_json_escape "$_chk")"
        return 1
      fi
      mkdir -p "$VDKV_STAGING_DIR" || return 1
      cp -f "$_vault/omk_system_keys.sqlite" "$VDKV_STAGING_DIR/keymaster.db.tmp" && \
        mv -f "$VDKV_STAGING_DIR/keymaster.db.tmp" "$VDKV_STAGING_DIR/keymaster.db"
      : > "$VDKV_STAGING_DIR/.omk_cross_format"
      rm -f "$VDKV_OMK_DIR/crash_count" 2>/dev/null || true
      kv_write_post_fs_script || return 1
      _needs_reboot="true"
    fi
  fi

  _vec_restored=""
  if [ -f "$_vault/vector_scope.txt" ] && [ -x "$VDKV_VECTOR_CLI" ]; then
    while IFS= read -r _vp; do
      _vp=$(printf '%s' "$_vp" | tr -d '\r' | awk '{gsub(/^[ \t]+|[ \t]+$/, ""); print}')
      [ -n "$_vp" ] || continue
      vdkv_validate_pkg "$_vp" || continue
      omk_is_protected_pkg "$_vp" && continue
      if omk_vector_sync_add "$_vp"; then
        _vec_restored="${_vec_restored}${_vec_restored:+
}${_vp}"
      fi
    done < "$_vault/vector_scope.txt"
  fi

  _restored_json=$(printf '%s\n' "$_restored" | vdkv_json_string_array_from_lines)
  _vec_restored_json=$(printf '%s\n' "$_vec_restored" | vdkv_json_string_array_from_lines)
  printf '{"ok":true,"vault_dir":"%s","cross_format":%s,"needs_reboot":%s,"restored_files":%s,"vector_restored":%s,"post_fs_script":"%s"}\n' \
    "$(vdkv_json_escape "$_vault")" "$_cross" "$_needs_reboot" "$_restored_json" "$_vec_restored_json" "$(vdkv_json_escape "$VDKV_POST_FS_SCRIPT")"
  return 0
}

# =============================================================================
# 2. Per-App Keystore Export & UID-Remapped SQLite Merge
# =============================================================================

# Export (domain=0, namespace=$uid) rows from clean snapshot DB into $out_db preserving live DDL.
kv_export_uid_keystore_sqlite() {
  _src_db="$1"
  _uid="$2"
  _out_db="$3"
  vdkv_validate_uint "$_uid" || return 1
  rm -f "$_out_db" "${_out_db}-wal" "${_out_db}-shm" "${_out_db}-journal"

  kv_sqlite_table_exists "$_src_db" "keyentry" || return 1

  _td=$(vdkv_mktemp_dir "vdkv_kexp") || return 1
  _sql="$_td/export.sql"
  _src_q=$(printf '%s' "$_src_db" | sed "s/'/''/g")

  {
    # Recreate exact live DDL for the 5 keystore2 tables present in src
    for _t in keyentry blobentry blobmetadata keyparameter keymetadata; do
      _ddl=$(vdkv_sqlite3 "$_src_db" "SELECT sql FROM sqlite_master WHERE type='table' AND name='${_t}';" 2>/dev/null)
      if [ -n "$_ddl" ]; then
        printf '%s;\n' "$_ddl"
      fi
    done

    printf "ATTACH DATABASE '%s' AS src;\n" "$_src_q"
    printf 'BEGIN IMMEDIATE;\n'
    printf 'INSERT INTO main.keyentry SELECT * FROM src.keyentry WHERE domain = 0 AND namespace = %s;\n' "$_uid"

    if kv_sqlite_table_exists "$_src_db" "blobentry"; then
      printf 'INSERT INTO main.blobentry SELECT * FROM src.blobentry WHERE keyentryid IN (SELECT id FROM main.keyentry);\n'
      if kv_sqlite_table_exists "$_src_db" "blobmetadata"; then
        printf 'INSERT INTO main.blobmetadata SELECT * FROM src.blobmetadata WHERE blobentryid IN (SELECT id FROM main.blobentry);\n'
      fi
    fi
    if kv_sqlite_table_exists "$_src_db" "keyparameter"; then
      printf 'INSERT INTO main.keyparameter SELECT * FROM src.keyparameter WHERE keyentryid IN (SELECT id FROM main.keyentry);\n'
    fi
    if kv_sqlite_table_exists "$_src_db" "keymetadata"; then
      printf 'INSERT INTO main.keymetadata SELECT * FROM src.keymetadata WHERE keyentryid IN (SELECT id FROM main.keyentry);\n'
    fi

    printf 'COMMIT;\nDETACH DATABASE src;\nPRAGMA integrity_check;\n'
  } > "$_sql"

  _chk=$(vdkv_sqlite3 "$_out_db" < "$_sql" 2>/dev/null | tr -d '\r' | tail -n 1)
  rm -rf "$_td"
  [ "$_chk" = "ok" ]
}

# Merge $exported_db into $target_db remapping namespace -> $new_uid.
# - Allocates random positive 62-bit keyentry.id ((random() & 0x3FFFFFFFFFFFFFFF) + 1)
# - Allocates monotonic blobentry.id (MAX(id) + seq)
# - Omits blobmetadata.id so SQLite auto-increments PK cleanly
# - Replaces colliding (domain=0, namespace=new_uid, alias IS src.alias) rows
# Prints "<merged_keys> <merged_blobs>" on stdout.
kv_merge_keystore_sqlite() {
  _target_db="$1"
  _export_db="$2"
  _new_uid="$3"
  vdkv_validate_uint "$_new_uid" || return 1
  [ -f "$_target_db" ] && [ -f "$_export_db" ] || return 1

  kv_sqlite_table_exists "$_target_db" "keyentry" || return 1
  kv_sqlite_table_exists "$_export_db" "keyentry" || return 1

  _src_cnt=$(vdkv_sqlite3 "$_export_db" "SELECT COUNT(*) FROM keyentry;" 2>/dev/null | tr -d '\r')
  if ! vdkv_validate_uint "$_src_cnt" || [ "$_src_cnt" -eq 0 ]; then
    printf '0 0\n'
    return 0
  fi

  _key_cols=$(kv_sqlite_common_cols "$_export_db" "$_target_db" "keyentry")
  [ -n "$_key_cols" ] || return 1

  _key_ins_cols=$(printf '%s\n' "$_key_cols" | awk 'NF>0 {printf "%s\"%s\"", (c++?", ":""), $1}')
  _key_sel_cols=$(printf '%s\n' "$_key_cols" | awk -v nuid="$_new_uid" '
    NF>0 {
      if (c++) printf ", "
      if ($1 == "id") printf "km.new_id"
      else if ($1 == "namespace") printf "%s", nuid
      else printf "s.\"%s\"", $1
    }
  ')

  _has_be=0
  _be_ins_cols=""
  _be_sel_cols=""
  if kv_sqlite_table_exists "$_export_db" "blobentry" && kv_sqlite_table_exists "$_target_db" "blobentry"; then
    _be_cols=$(kv_sqlite_common_cols "$_export_db" "$_target_db" "blobentry")
    if [ -n "$_be_cols" ]; then
      _has_be=1
      _be_ins_cols=$(printf '%s\n' "$_be_cols" | awk 'NF>0 {printf "%s\"%s\"", (c++?", ":""), $1}')
      _be_sel_cols=$(printf '%s\n' "$_be_cols" | awk '
        NF>0 {
          if (c++) printf ", "
          if ($1 == "id") printf "bm.new_id"
          else if ($1 == "keyentryid") printf "km.new_id"
          else printf "s.\"%s\"", $1
        }
      ')
    fi
  fi

  _has_bm=0
  _bm_ins_cols=""
  _bm_sel_cols=""
  if [ "$_has_be" -eq 1 ] && kv_sqlite_table_exists "$_export_db" "blobmetadata" && kv_sqlite_table_exists "$_target_db" "blobmetadata"; then
    # CRITICAL: omit auto-increment PK `id` column so OMK keymaster.db never hits PK collision!
    _bm_cols=$(kv_sqlite_common_cols "$_export_db" "$_target_db" "blobmetadata" "id")
    if [ -n "$_bm_cols" ]; then
      _has_bm=1
      _bm_ins_cols=$(printf '%s\n' "$_bm_cols" | awk 'NF>0 {printf "%s\"%s\"", (c++?", ":""), $1}')
      _bm_sel_cols=$(printf '%s\n' "$_bm_cols" | awk '
        NF>0 {
          if (c++) printf ", "
          if ($1 == "blobentryid") printf "bm.new_id"
          else printf "s.\"%s\"", $1
        }
      ')
    fi
  fi

  _has_kp=0; _kp_ins_cols=""; _kp_sel_cols=""
  if kv_sqlite_table_exists "$_export_db" "keyparameter" && kv_sqlite_table_exists "$_target_db" "keyparameter"; then
    _kp_cols=$(kv_sqlite_common_cols "$_export_db" "$_target_db" "keyparameter")
    if [ -n "$_kp_cols" ]; then
      _has_kp=1
      _kp_ins_cols=$(printf '%s\n' "$_kp_cols" | awk 'NF>0 {printf "%s\"%s\"", (c++?", ":""), $1}')
      _kp_sel_cols=$(printf '%s\n' "$_kp_cols" | awk '
        NF>0 {
          if (c++) printf ", "
          if ($1 == "keyentryid") printf "km.new_id"
          else printf "s.\"%s\"", $1
        }
      ')
    fi
  fi

  _has_km=0; _km_ins_cols=""; _km_sel_cols=""
  if kv_sqlite_table_exists "$_export_db" "keymetadata" && kv_sqlite_table_exists "$_target_db" "keymetadata"; then
    _km_cols=$(kv_sqlite_common_cols "$_export_db" "$_target_db" "keymetadata")
    if [ -n "$_km_cols" ]; then
      _has_km=1
      _km_ins_cols=$(printf '%s\n' "$_km_cols" | awk 'NF>0 {printf "%s\"%s\"", (c++?", ":""), $1}')
      _km_sel_cols=$(printf '%s\n' "$_km_cols" | awk '
        NF>0 {
          if (c++) printf ", "
          if ($1 == "keyentryid") printf "km.new_id"
          else printf "s.\"%s\"", $1
        }
      ')
    fi
  fi

  _td=$(vdkv_mktemp_dir "vdkv_kmrg") || return 1
  _sql="$_td/merge.sql"
  _exp_q=$(printf '%s' "$_export_db" | sed "s/'/''/g")

  {
    printf "ATTACH DATABASE '%s' AS src;\n" "$_exp_q"
    printf 'BEGIN IMMEDIATE;\n'

    # 1. Remove colliding aliases under (domain=0, namespace=new_uid)
    printf 'CREATE TEMP TABLE _collide_kids(id INTEGER PRIMARY KEY);\n'
    printf 'INSERT INTO _collide_kids(id) SELECT m.id FROM main.keyentry m WHERE m.domain = 0 AND m.namespace = %s AND EXISTS (SELECT 1 FROM src.keyentry s WHERE m.alias IS s.alias);\n' "$_new_uid"
    if kv_sqlite_table_exists "$_target_db" "blobentry"; then
      if kv_sqlite_table_exists "$_target_db" "blobmetadata"; then
        printf 'DELETE FROM main.blobmetadata WHERE blobentryid IN (SELECT id FROM main.blobentry WHERE keyentryid IN (SELECT id FROM _collide_kids));\n'
      fi
      printf 'DELETE FROM main.blobentry WHERE keyentryid IN (SELECT id FROM _collide_kids);\n'
    fi
    for _t in keyparameter keymetadata grant; do
      if kv_sqlite_table_exists "$_target_db" "$_t"; then
        printf 'DELETE FROM main."%s" WHERE keyentryid IN (SELECT id FROM _collide_kids);\n' "$_t"
      fi
    done
    printf 'DELETE FROM main.keyentry WHERE id IN (SELECT id FROM _collide_kids);\n'

    # 2. Allocate random positive 62-bit keyentry.id: (random() & 0x3FFFFFFFFFFFFFFF) + 1
    printf 'CREATE TEMP TABLE _kid_map(old_id INTEGER PRIMARY KEY, new_id INTEGER UNIQUE);\n'
    printf 'INSERT INTO _kid_map(old_id, new_id) SELECT id, (random() & 4611686018427387903) + 1 FROM src.keyentry;\n'
    printf 'UPDATE _kid_map SET new_id = (random() & 4611686018427387903) + 1 WHERE new_id IN (SELECT id FROM main.keyentry);\n'

    # 3. Insert remapped keyentry rows
    printf 'INSERT INTO main.keyentry (%s) SELECT %s FROM src.keyentry s JOIN _kid_map km ON s.id = km.old_id;\n' \
      "$_key_ins_cols" "$_key_sel_cols"

    # 4. Allocate monotonic blobentry.id and insert remapped blobentry + blobmetadata
    if [ "$_has_be" -eq 1 ]; then
      printf 'CREATE TEMP TABLE _bid_map(seq INTEGER PRIMARY KEY AUTOINCREMENT, old_id INTEGER UNIQUE, new_id INTEGER UNIQUE);\n'
      printf 'INSERT INTO _bid_map(old_id) SELECT b.id FROM src.blobentry b WHERE b.keyentryid IN (SELECT old_id FROM _kid_map) ORDER BY b.id;\n'
      printf 'UPDATE _bid_map SET new_id = COALESCE((SELECT MAX(id) FROM main.blobentry), 0) + seq;\n'
      printf 'INSERT INTO main.blobentry (%s) SELECT %s FROM src.blobentry s JOIN _bid_map bm ON s.id = bm.old_id JOIN _kid_map km ON s.keyentryid = km.old_id;\n' \
        "$_be_ins_cols" "$_be_sel_cols"
      if [ "$_has_bm" -eq 1 ]; then
        printf 'INSERT INTO main.blobmetadata (%s) SELECT %s FROM src.blobmetadata s JOIN _bid_map bm ON s.blobentryid = bm.old_id;\n' \
          "$_bm_ins_cols" "$_bm_sel_cols"
      fi
    fi

    # 5. Insert remapped keyparameter & keymetadata
    if [ "$_has_kp" -eq 1 ]; then
      printf 'INSERT INTO main.keyparameter (%s) SELECT %s FROM src.keyparameter s JOIN _kid_map km ON s.keyentryid = km.old_id;\n' \
        "$_kp_ins_cols" "$_kp_sel_cols"
    fi
    if [ "$_has_km" -eq 1 ]; then
      printf 'INSERT INTO main.keymetadata (%s) SELECT %s FROM src.keymetadata s JOIN _kid_map km ON s.keyentryid = km.old_id;\n' \
        "$_km_ins_cols" "$_km_sel_cols"
    fi

    if [ "$_has_be" -eq 1 ]; then
      printf "SELECT 'COUNTS|' || (SELECT COUNT(*) FROM _kid_map) || '|' || (SELECT COUNT(*) FROM _bid_map);\n"
    else
      printf "SELECT 'COUNTS|' || (SELECT COUNT(*) FROM _kid_map) || '|0';\n"
    fi
    printf 'COMMIT;\nDETACH DATABASE src;\nPRAGMA integrity_check;\n'
  } > "$_sql"

  # Retry up to 3 times in the astronomically unlikely case of a 62-bit random ID collision
  _attempt=0
  _ok=0
  _out=""
  while [ "$_attempt" -lt 3 ]; do
    _attempt=$((_attempt + 1))
    if _out=$(vdkv_sqlite3 "$_target_db" < "$_sql" 2>/dev/null); then
      _chk=$(printf '%s\n' "$_out" | tr -d '\r' | tail -n 1)
      if [ "$_chk" = "ok" ]; then
        _ok=1
        break
      fi
    fi
  done

  rm -rf "$_td"
  [ "$_ok" -eq 1 ] || return 1

  _counts=$(printf '%s\n' "$_out" | tr -d '\r' | awk -F'|' '$1 == "COUNTS" { print $2, $3; exit }')
  [ -n "$_counts" ] || _counts="0 0"
  printf '%s\n' "$_counts"
  return 0
}

kv_backup_keystore() {
  _pkg="$1"
  _snap_dir="$2"
  _backup_root=$(kv_infer_backup_root "$_snap_dir" "${3:-}")

  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s"}\n' "$(vdkv_json_escape "$_pkg")"
    return 1
  fi
  if ! kv_validate_safe_path "$_snap_dir" || ! kv_validate_safe_path "$_backup_root"; then
    printf '{"ok":false,"error":"invalid_path"}\n'
    return 1
  fi

  mkdir -p "$_snap_dir" || return 1
  _uid=$(vdkv_get_pkg_uid "$_pkg" 2>/dev/null || true)
  if ! vdkv_validate_uint "$_uid"; then
    printf '{"ok":false,"error":"package_not_installed","package":"%s"}\n' "$_pkg"
    return 1
  fi

  # Refresh master OMK vault (<backup_root>/_omk_vault/)
  _vault_updated="false"
  if [ -f "$VDKV_OMK_DIR/config.toml" ] || [ -f "$VDKV_OMK_KEYMASTER_DB" ]; then
    if kv_backup_vault "$_backup_root" >/dev/null 2>&1; then
      _vault_updated="true"
    fi
  fi

  _in_scoop="false"
  for _p in $(omk_read_scoop_lines "$VDKV_OMK_DIR/injector.toml"); do
    if [ "$_p" = "$_pkg" ]; then _in_scoop="true"; break; fi
  done

  _in_vec="false"
  if [ -x "$VDKV_VECTOR_CLI" ] && omk_vector_has_pkg "$_pkg"; then
    _in_vec="true"
  fi

  _cfg_hash=""
  [ -f "$VDKV_OMK_DIR/config.toml" ] && _cfg_hash=$(vdkv_sha256 "$VDKV_OMK_DIR/config.toml" 2>/dev/null || true)

  _k_cnt=0
  _b_cnt=0
  _s_cnt=0

  if [ -f "$VDKV_OMK_KEYMASTER_DB" ]; then
    _td=$(vdkv_mktemp_dir "vdkv_kbkp") || return 1
    if vdkv_sqlite_snapshot "$VDKV_OMK_KEYMASTER_DB" "$_td/omk.db"; then
      _out_ks="$_snap_dir/keystore_rows.sqlite"
      if kv_export_uid_keystore_sqlite "$_td/omk.db" "$_uid" "$_out_ks.tmp"; then
        _k_cnt=$(vdkv_sqlite3 "$_out_ks.tmp" "SELECT COUNT(*) FROM keyentry;" 2>/dev/null | tr -d '\r')
        vdkv_validate_uint "$_k_cnt" || _k_cnt=0
        if kv_sqlite_table_exists "$_out_ks.tmp" "blobentry"; then
          _b_cnt=$(vdkv_sqlite3 "$_out_ks.tmp" "SELECT COUNT(*) FROM blobentry;" 2>/dev/null | tr -d '\r')
          vdkv_validate_uint "$_b_cnt" || _b_cnt=0
          if kv_sqlite_table_exists "$_out_ks.tmp" "blobmetadata"; then
            _s_cnt=$(vdkv_sqlite3 "$_out_ks.tmp" "
              SELECT COUNT(DISTINCT b.keyentryid) FROM blobentry b
              JOIN blobmetadata m ON m.blobentryid = b.id
              WHERE (m.tag = 0 AND m.data IS NOT NULL AND CAST(m.data AS INTEGER) != 0) OR m.tag IN (1, 2, 3);
            " 2>/dev/null | tr -d '\r')
            vdkv_validate_uint "$_s_cnt" || _s_cnt=0
          fi
        fi
        if [ "$_k_cnt" -gt 0 ]; then
          mv -f "$_out_ks.tmp" "$_out_ks"
        else
          rm -f "$_out_ks.tmp" "$_out_ks"
        fi
      else
        rm -f "$_out_ks.tmp"
      fi
    fi
    rm -rf "$_td"
  fi

  _now=$(kv_utc_now)
  cat > "$_snap_dir/omk_meta.json.tmp" <<EOF
{
  "package": "$_pkg",
  "old_uid": $_uid,
  "keystore_entries": $_k_cnt,
  "blob_entries": $_b_cnt,
  "super_encrypted_entries": $_s_cnt,
  "in_omk_scoop": $_in_scoop,
  "in_vector_scope": $_in_vec,
  "config_sha256": "$(vdkv_json_escape "$_cfg_hash")",
  "created_utc": "$_now"
}
EOF
  mv -f "$_snap_dir/omk_meta.json.tmp" "$_snap_dir/omk_meta.json"

  printf '{"ok":true,"package":"%s","old_uid":%s,"keystore_entries":%s,"blob_entries":%s,"super_encrypted_entries":%s,"in_omk_scoop":%s,"in_vector_scope":%s,"vault_updated":%s}\n' \
    "$_pkg" "$_uid" "$_k_cnt" "$_b_cnt" "$_s_cnt" "$_in_scoop" "$_in_vec" "$_vault_updated"
  return 0
}

kv_restore_keystore() {
  _pkg=""
  _snap_dir=""
  _backup_root=""
  _new_uid=""
  _dry_run=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run) _dry_run=1 ;;
      --new-uid) shift; _new_uid="$1" ;;
      --backup-root) shift; _backup_root="$1" ;;
      *)
        if [ -z "$_pkg" ]; then _pkg="$1"
        elif [ -z "$_snap_dir" ]; then _snap_dir="$1"
        elif [ -z "$_backup_root" ]; then _backup_root="$1"
        elif [ -z "$_new_uid" ]; then _new_uid="$1"
        fi
        ;;
    esac
    shift
  done

  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s"}\n' "$(vdkv_json_escape "$_pkg")"
    return 1
  fi
  _backup_root=$(kv_infer_backup_root "$_snap_dir" "$_backup_root")
  if ! kv_validate_safe_path "$_snap_dir" || ! kv_validate_safe_path "$_backup_root"; then
    printf '{"ok":false,"error":"invalid_path"}\n'
    return 1
  fi

  if ! vdkv_validate_uint "$_new_uid"; then
    _new_uid=$(vdkv_get_pkg_uid "$_pkg" 2>/dev/null || true)
  fi
  if ! vdkv_validate_uint "$_new_uid"; then
    printf '{"ok":false,"error":"package_not_installed","package":"%s"}\n' "$_pkg"
    return 1
  fi

  _ks_export="$_snap_dir/keystore_rows.sqlite"
  _vault="${_backup_root}/_omk_vault"
  _cross="false"
  if kv_is_cross_format "$_vault"; then
    _cross="true"
  fi

  if [ ! -f "$_ks_export" ]; then
    # Even with 0 stored keys, restore recorded OMK scoop / Vector scope membership from omk_meta.json!
    if [ "$_dry_run" -eq 0 ] && [ -r "$_snap_dir/omk_meta.json" ] && ! omk_is_protected_pkg "$_pkg"; then
      if awk '/"in_omk_scoop"[ \t]*:[ \t]*true/ { f=1; exit } END { exit f ? 0 : 1 }' "$_snap_dir/omk_meta.json" 2>/dev/null; then
        omk_add "$_pkg" >/dev/null 2>&1 || true
      fi
      if [ -x "$VDKV_VECTOR_CLI" ] && awk '/"in_vector_scope"[ \t]*:[ \t]*true/ { f=1; exit } END { exit f ? 0 : 1 }' "$_snap_dir/omk_meta.json" 2>/dev/null; then
        omk_vector_sync_add "$_pkg" >/dev/null 2>&1 || true
      fi
    fi
    printf '{"ok":true,"package":"%s","new_uid":%s,"cross_format":%s,"keystore_merged":0,"blobs_merged":0,"needs_reboot":false,"skipped":true}\n' \
      "$_pkg" "$_new_uid" "$_cross"
    return 0
  fi

  _td=$(vdkv_mktemp_dir "vdkv_krst") || return 1
  _work_db="$_td/keymaster_work.sqlite"

  # Multi-app batch restore accumulation: reuse existing staged keymaster.db if already seeded!
  if [ -f "$VDKV_STAGING_DIR/keymaster.db" ]; then
    cp -f "$VDKV_STAGING_DIR/keymaster.db" "$_work_db" || { rm -rf "$_td"; return 1; }
  elif [ "$_cross" = "true" ] || [ ! -f "$VDKV_OMK_KEYMASTER_DB" ]; then
    if [ -f "$_vault/omk_system_keys.sqlite" ]; then
      # CRITICAL CROSS-FORMAT FIX: Seed keymaster.db with vault system keys (boot_level_key, USER_SUPER_KEY)
      # matching the restored config.toml root_kek_seed & keymint.dat!
      cp -f "$_vault/omk_system_keys.sqlite" "$_work_db" || { rm -rf "$_td"; return 1; }
    elif [ -f "$VDKV_OMK_KEYMASTER_DB" ]; then
      vdkv_sqlite_snapshot "$VDKV_OMK_KEYMASTER_DB" "$_work_db" || { rm -rf "$_td"; return 1; }
    else
      rm -rf "$_td"
      printf '{"ok":false,"error":"no_base_keymaster_db","message":"Neither live keymaster.db nor _omk_vault/omk_system_keys.sqlite exists"}\n'
      return 1
    fi
  else
    vdkv_sqlite_snapshot "$VDKV_OMK_KEYMASTER_DB" "$_work_db" || { rm -rf "$_td"; return 1; }
  fi

  _counts=$(kv_merge_keystore_sqlite "$_work_db" "$_ks_export" "$_new_uid") || {
    rm -rf "$_td"
    printf '{"ok":false,"error":"keystore_merge_failed","package":"%s"}\n' "$_pkg"
    return 1
  }
  _k_cnt=$(printf '%s' "$_counts" | awk '{print $1+0}')
  _b_cnt=$(printf '%s' "$_counts" | awk '{print $2+0}')

  _needs_reboot="false"
  if [ "$_dry_run" -eq 0 ] && { [ "$_k_cnt" -gt 0 ] || [ "$_cross" = "true" ]; }; then
    mkdir -p "$VDKV_STAGING_DIR" || { rm -rf "$_td"; return 1; }
    if [ "$_cross" = "true" ] && [ -d "$_vault" ] && [ ! -f "$VDKV_STAGING_DIR/.omk_cross_format" ]; then
      # Restore vault config.toml, injector.toml, keybox.xml, keymint.dat and clear crash_count
      kv_restore_omk_files_from_vault "$_vault" 1 >/dev/null || { rm -rf "$_td"; return 1; }
      : > "$VDKV_STAGING_DIR/.omk_cross_format"
    fi
    rm -f "$VDKV_OMK_DIR/crash_count" 2>/dev/null || true
    cp -f "$_work_db" "$VDKV_STAGING_DIR/keymaster.db.tmp" && \
      mv -f "$VDKV_STAGING_DIR/keymaster.db.tmp" "$VDKV_STAGING_DIR/keymaster.db"

    # Ensure restored non-GMS package is in OMK scoop; only restore Vector scope if snapshot recorded in_vector_scope=true.
    if ! omk_is_protected_pkg "$_pkg"; then
      omk_add "$_pkg" --no-reload >/dev/null 2>&1 || true
      if [ -r "$_snap_dir/omk_meta.json" ] && [ -x "$VDKV_VECTOR_CLI" ]; then
        if awk '/"in_vector_scope"[ \t]*:[ \t]*true/ { f=1; exit } END { exit f ? 0 : 1 }' "$_snap_dir/omk_meta.json" 2>/dev/null; then
          omk_vector_sync_add "$_pkg" >/dev/null 2>&1 || true
        fi
      fi
    fi

    kv_write_post_fs_script || { rm -rf "$_td"; return 1; }
    _needs_reboot="true"
  fi

  rm -rf "$_td"
  printf '{"ok":true,"package":"%s","new_uid":%s,"cross_format":%s,"keystore_merged":%s,"blobs_merged":%s,"dry_run":%s,"needs_reboot":%s}\n' \
    "$_pkg" "$_new_uid" "$_cross" "$_k_cnt" "$_b_cnt" "$([ "$_dry_run" -eq 1 ] && printf true || printf false)" "$_needs_reboot"
  return 0
}

# =============================================================================
# 3. AccountManager Backup & Aligned CE/DE Restore
# =============================================================================

kv_backup_accounts() {
  _pkg="$1"
  _snap_dir="$2"

  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s"}\n' "$(vdkv_json_escape "$_pkg")"
    return 1
  fi
  if ! kv_validate_safe_path "$_snap_dir"; then
    printf '{"ok":false,"error":"invalid_path"}\n'
    return 1
  fi

  mkdir -p "$_snap_dir" || return 1
  _uid=$(vdkv_get_pkg_uid "$_pkg" 2>/dev/null || printf '0')
  vdkv_validate_uint "$_uid" || _uid=0

  _types=$(vdkv_discover_account_types "$_pkg")
  _types_json=$(printf '%s\n' "$_types" | vdkv_json_string_array_from_lines)
  _acct_cnt=0

  if [ -n "$_types" ] && [ -f "$VDKV_ACCOUNTS_CE_DB" ] && [ -f "$VDKV_ACCOUNTS_DE_DB" ]; then
    _td=$(vdkv_mktemp_dir "vdkv_abkp") || return 1
    if vdkv_sqlite_snapshot "$VDKV_ACCOUNTS_CE_DB" "$_td/ce.db" && \
       vdkv_sqlite_snapshot "$VDKV_ACCOUNTS_DE_DB" "$_td/de.db"; then

      if kv_sqlite_table_exists "$_td/ce.db" "accounts" && kv_sqlite_table_exists "$_td/de.db" "accounts"; then
        _in_list=""
        _old_ifs="$IFS"
        IFS='
'
        for _at in $_types; do
          [ -n "$_at" ] || continue
          _qt=$(vdkv_sql_quote "$_at")
          _in_list="${_in_list}${_in_list:+,}${_qt}"
        done
        IFS="$_old_ifs"

        if [ -n "$_in_list" ]; then
          _exp_db="$_td/accounts_export.sqlite"
          _ce_q=$(printf '%s' "$_td/ce.db" | sed "s/'/''/g")
          _de_q=$(printf '%s' "$_td/de.db" | sed "s/'/''/g")
          _sql="$_td/export_accts.sql"

          {
            cat <<'EOSQL'
CREATE TABLE exp_accounts (
  old_id INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  type TEXT NOT NULL,
  password TEXT,
  previous_name TEXT,
  last_password_entry_time_millis_epoch INTEGER DEFAULT 0
);
CREATE TABLE exp_authtokens (
  old_accounts_id INTEGER NOT NULL,
  type TEXT NOT NULL,
  authtoken TEXT
);
CREATE TABLE exp_extras (
  old_accounts_id INTEGER NOT NULL,
  key TEXT NOT NULL,
  value TEXT
);
CREATE TABLE exp_grants (
  old_accounts_id INTEGER NOT NULL,
  auth_token_type TEXT NOT NULL,
  uid INTEGER NOT NULL
);
CREATE TABLE exp_visibility (
  old_accounts_id INTEGER NOT NULL,
  _package TEXT NOT NULL,
  value INTEGER
);
EOSQL
            printf "ATTACH DATABASE '%s' AS ce;\n" "$_ce_q"
            printf "ATTACH DATABASE '%s' AS de;\n" "$_de_q"
            printf 'BEGIN IMMEDIATE;\n'
            printf 'INSERT INTO exp_accounts(old_id, name, type, password, previous_name, last_password_entry_time_millis_epoch)\n'
            printf 'SELECT ca._id, ca.name, ca.type, ca.password, da.previous_name, COALESCE(da.last_password_entry_time_millis_epoch, 0)\n'
            printf 'FROM ce.accounts ca LEFT JOIN de.accounts da ON da._id = ca._id\n'
            printf 'WHERE ca.type IN (%s);\n' "$_in_list"

            if kv_sqlite_table_exists "$_td/ce.db" "authtokens"; then
              printf 'INSERT INTO exp_authtokens(old_accounts_id, type, authtoken) SELECT accounts_id, type, authtoken FROM ce.authtokens WHERE accounts_id IN (SELECT old_id FROM exp_accounts);\n'
            fi
            if kv_sqlite_table_exists "$_td/ce.db" "extras"; then
              printf 'INSERT INTO exp_extras(old_accounts_id, key, value) SELECT accounts_id, key, value FROM ce.extras WHERE accounts_id IN (SELECT old_id FROM exp_accounts);\n'
            fi
            if kv_sqlite_table_exists "$_td/de.db" "grants"; then
              printf 'INSERT INTO exp_grants(old_accounts_id, auth_token_type, uid) SELECT accounts_id, auth_token_type, uid FROM de.grants WHERE accounts_id IN (SELECT old_id FROM exp_accounts);\n'
            fi
            if kv_sqlite_table_exists "$_td/de.db" "visibility"; then
              printf 'INSERT INTO exp_visibility(old_accounts_id, _package, value) SELECT accounts_id, _package, value FROM de.visibility WHERE accounts_id IN (SELECT old_id FROM exp_accounts);\n'
            fi
            printf 'COMMIT;\nDETACH DATABASE ce;\nDETACH DATABASE de;\n'
          } > "$_sql"

          if vdkv_sqlite3 "$_exp_db" < "$_sql" >/dev/null 2>&1; then
            _c=$(vdkv_sqlite3 "$_exp_db" "SELECT COUNT(*) FROM exp_accounts;" 2>/dev/null | tr -d '\r')
            vdkv_validate_uint "$_c" && _acct_cnt="$_c"
            if [ "$_acct_cnt" -gt 0 ]; then
              vdkv_sqlite3 "$_exp_db" ".dump" > "$_snap_dir/accounts.sql.tmp" 2>/dev/null && \
                mv -f "$_snap_dir/accounts.sql.tmp" "$_snap_dir/accounts.sql"
            else
              rm -f "$_snap_dir/accounts.sql" "$_snap_dir/accounts.sql.tmp"
            fi
          fi
        fi
      fi
    fi
    rm -rf "$_td"
  fi

  _now=$(kv_utc_now)
  cat > "$_snap_dir/accounts_meta.json.tmp" <<EOF
{
  "package": "$_pkg",
  "old_uid": $_uid,
  "account_count": $_acct_cnt,
  "account_types": $_types_json,
  "created_utc": "$_now"
}
EOF
  mv -f "$_snap_dir/accounts_meta.json.tmp" "$_snap_dir/accounts_meta.json"

  printf '{"ok":true,"package":"%s","old_uid":%s,"account_entries":%s,"account_types":%s}\n' \
    "$_pkg" "$_uid" "$_acct_cnt" "$_types_json"
  return 0
}

kv_restore_accounts() {
  _pkg=""
  _snap_dir=""
  _old_uid=""
  _new_uid=""
  _dry_run=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run) _dry_run=1 ;;
      --old-uid) shift; _old_uid="$1" ;;
      --new-uid) shift; _new_uid="$1" ;;
      *)
        if [ -z "$_pkg" ]; then _pkg="$1"
        elif [ -z "$_snap_dir" ]; then _snap_dir="$1"
        elif [ -z "$_old_uid" ]; then _old_uid="$1"
        elif [ -z "$_new_uid" ]; then _new_uid="$1"
        fi
        ;;
    esac
    shift
  done

  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s"}\n' "$(vdkv_json_escape "$_pkg")"
    return 1
  fi
  if ! kv_validate_safe_path "$_snap_dir"; then
    printf '{"ok":false,"error":"invalid_path"}\n'
    return 1
  fi

  _acct_sql="$_snap_dir/accounts.sql"
  if [ ! -f "$_acct_sql" ]; then
    printf '{"ok":true,"package":"%s","accounts_merged":0,"needs_reboot":false,"skipped":true}\n' "$_pkg"
    return 0
  fi

  _old_uid=$(kv_resolve_old_uid "$_snap_dir" "$_old_uid" 2>/dev/null || printf '0')
  vdkv_validate_uint "$_old_uid" || _old_uid=0

  if ! vdkv_validate_uint "$_new_uid"; then
    _new_uid=$(vdkv_get_pkg_uid "$_pkg" 2>/dev/null || true)
  fi
  if ! vdkv_validate_uint "$_new_uid"; then
    printf '{"ok":false,"error":"package_not_installed","package":"%s"}\n' "$_pkg"
    return 1
  fi

  if [ ! -f "$VDKV_ACCOUNTS_CE_DB" ] || [ ! -f "$VDKV_ACCOUNTS_DE_DB" ]; then
    printf '{"ok":false,"error":"accounts_dbs_missing"}\n'
    return 1
  fi

  _td=$(vdkv_mktemp_dir "vdkv_arst") || return 1
  _exp_db="$_td/exp.sqlite"
  if ! vdkv_sqlite3 "$_exp_db" < "$_acct_sql" >/dev/null 2>&1; then
    rm -rf "$_td"
    printf '{"ok":false,"error":"invalid_accounts_sql"}\n'
    return 1
  fi
  if ! kv_sqlite_table_exists "$_exp_db" "exp_accounts"; then
    rm -rf "$_td"
    printf '{"ok":false,"error":"missing_exp_accounts_table"}\n'
    return 1
  fi
  _exp_cnt=$(vdkv_sqlite3 "$_exp_db" "SELECT COUNT(*) FROM exp_accounts;" 2>/dev/null | tr -d '\r')
  if ! vdkv_validate_uint "$_exp_cnt" || [ "$_exp_cnt" -eq 0 ]; then
    rm -rf "$_td"
    printf '{"ok":true,"package":"%s","accounts_merged":0,"needs_reboot":false,"skipped":true}\n' "$_pkg"
    return 0
  fi

  # Multi-app batch restore accumulation: reuse staged DBs if already present!
  _work_ce="$_td/accounts_ce.db"
  _work_de="$_td/accounts_de.db"
  if [ -f "$VDKV_STAGING_DIR/accounts_ce.db" ] && [ -f "$VDKV_STAGING_DIR/accounts_de.db" ]; then
    cp -f "$VDKV_STAGING_DIR/accounts_ce.db" "$_work_ce" || { rm -rf "$_td"; return 1; }
    cp -f "$VDKV_STAGING_DIR/accounts_de.db" "$_work_de" || { rm -rf "$_td"; return 1; }
  else
    vdkv_sqlite_snapshot "$VDKV_ACCOUNTS_CE_DB" "$_work_ce" || { rm -rf "$_td"; return 1; }
    vdkv_sqlite_snapshot "$VDKV_ACCOUNTS_DE_DB" "$_work_de" || { rm -rf "$_td"; return 1; }
  fi

  _de_q=$(printf '%s' "$_work_de" | sed "s/'/''/g")
  _exp_q=$(printf '%s' "$_exp_db" | sed "s/'/''/g")
  _msql="$_td/merge_accts.sql"

  {
    printf "ATTACH DATABASE '%s' AS de;\n" "$_de_q"
    printf "ATTACH DATABASE '%s' AS exp;\n" "$_exp_q"
    printf 'BEGIN IMMEDIATE;\n'

    # 1. Remove any existing accounts with matching (name, type) across BOTH CE and DE
    printf 'CREATE TEMP TABLE _del_ce(id INTEGER PRIMARY KEY);\n'
    printf 'INSERT INTO _del_ce(id) SELECT a._id FROM main.accounts a WHERE EXISTS (SELECT 1 FROM exp.exp_accounts e WHERE e.name = a.name AND e.type = a.type);\n'
    if kv_sqlite_table_exists "$_work_ce" "authtokens"; then
      printf 'DELETE FROM main.authtokens WHERE accounts_id IN (SELECT id FROM _del_ce);\n'
    fi
    if kv_sqlite_table_exists "$_work_ce" "extras"; then
      printf 'DELETE FROM main.extras WHERE accounts_id IN (SELECT id FROM _del_ce);\n'
    fi
    printf 'DELETE FROM main.accounts WHERE _id IN (SELECT id FROM _del_ce);\n'

    printf 'CREATE TEMP TABLE _del_de(id INTEGER PRIMARY KEY);\n'
    printf 'INSERT INTO _del_de(id) SELECT a._id FROM de.accounts a WHERE EXISTS (SELECT 1 FROM exp.exp_accounts e WHERE e.name = a.name AND e.type = a.type);\n'
    if kv_sqlite_table_exists "$_work_de" "grants"; then
      printf 'DELETE FROM de.grants WHERE accounts_id IN (SELECT id FROM _del_de);\n'
    fi
    if kv_sqlite_table_exists "$_work_de" "visibility"; then
      printf 'DELETE FROM de.visibility WHERE accounts_id IN (SELECT id FROM _del_de);\n'
    fi
    printf 'DELETE FROM de.accounts WHERE _id IN (SELECT id FROM _del_de);\n'

    # 2. Compute unified next _id aligned identically across CE & DE!
    printf 'CREATE TEMP TABLE _base_id(val INTEGER);\n'
    printf 'INSERT INTO _base_id(val) SELECT CASE WHEN COALESCE((SELECT MAX(_id) FROM main.accounts), 0) >= COALESCE((SELECT MAX(_id) FROM de.accounts), 0) THEN COALESCE((SELECT MAX(_id) FROM main.accounts), 0) ELSE COALESCE((SELECT MAX(_id) FROM de.accounts), 0) END;\n'
    printf 'CREATE TEMP TABLE _acct_map(seq INTEGER PRIMARY KEY AUTOINCREMENT, old_id INTEGER UNIQUE, new_id INTEGER UNIQUE);\n'
    printf 'INSERT INTO _acct_map(old_id) SELECT old_id FROM exp.exp_accounts ORDER BY old_id;\n'
    printf 'UPDATE _acct_map SET new_id = (SELECT val FROM _base_id) + seq;\n'

    # 3. Insert aligned accounts into BOTH CE & DE
    printf 'INSERT INTO main.accounts(_id, name, type, password) SELECT am.new_id, e.name, e.type, e.password FROM exp.exp_accounts e JOIN _acct_map am ON e.old_id = am.old_id;\n'
    printf 'INSERT INTO de.accounts(_id, name, type, previous_name, last_password_entry_time_millis_epoch) SELECT am.new_id, e.name, e.type, e.previous_name, COALESCE(e.last_password_entry_time_millis_epoch, 0) FROM exp.exp_accounts e JOIN _acct_map am ON e.old_id = am.old_id;\n'

    # 4. Insert authtokens & extras into CE
    if kv_sqlite_table_exists "$_work_ce" "authtokens" && kv_sqlite_table_exists "$_exp_db" "exp_authtokens"; then
      printf 'INSERT INTO main.authtokens(accounts_id, type, authtoken) SELECT am.new_id, t.type, t.authtoken FROM exp.exp_authtokens t JOIN _acct_map am ON t.old_accounts_id = am.old_id;\n'
    fi
    if kv_sqlite_table_exists "$_work_ce" "extras" && kv_sqlite_table_exists "$_exp_db" "exp_extras"; then
      printf 'INSERT INTO main.extras(accounts_id, key, value) SELECT am.new_id, x.key, x.value FROM exp.exp_extras x JOIN _acct_map am ON x.old_accounts_id = am.old_id;\n'
    fi

    # 5. Insert grants (with UID remap old_uid -> new_uid!) & visibility into DE
    if kv_sqlite_table_exists "$_work_de" "grants" && kv_sqlite_table_exists "$_exp_db" "exp_grants"; then
      printf 'INSERT OR REPLACE INTO de.grants(accounts_id, auth_token_type, uid) SELECT am.new_id, g.auth_token_type, CASE WHEN g.uid = %s THEN %s ELSE g.uid END FROM exp.exp_grants g JOIN _acct_map am ON g.old_accounts_id = am.old_id;\n' \
        "$_old_uid" "$_new_uid"
    fi
    if kv_sqlite_table_exists "$_work_de" "visibility" && kv_sqlite_table_exists "$_exp_db" "exp_visibility"; then
      printf 'INSERT OR REPLACE INTO de.visibility(accounts_id, _package, value) SELECT am.new_id, v._package, v.value FROM exp.exp_visibility v JOIN _acct_map am ON v.old_accounts_id = am.old_id;\n'
    fi

    # 6. Keep sqlite_sequence aligned with max inserted _id
    if kv_sqlite_table_exists "$_work_ce" "sqlite_sequence"; then
      printf "UPDATE main.sqlite_sequence SET seq = CASE WHEN seq < (SELECT COALESCE(MAX(new_id), 0) FROM _acct_map) THEN (SELECT COALESCE(MAX(new_id), 0) FROM _acct_map) ELSE seq END WHERE name = 'accounts';\n"
    fi

    printf "SELECT 'MERGED|' || (SELECT COUNT(*) FROM _acct_map);\n"
    printf 'COMMIT;\n'
    printf 'DETACH DATABASE exp;\nDETACH DATABASE de;\n'
  } > "$_msql"

  _out=$(vdkv_sqlite3 "$_work_ce" < "$_msql" 2>/dev/null) || {
    rm -rf "$_td"
    printf '{"ok":false,"error":"accounts_merge_sql_failed","package":"%s"}\n' "$_pkg"
    return 1
  }

  _chk_ce=$(vdkv_sqlite3 "$_work_ce" "PRAGMA integrity_check;" 2>/dev/null | tr -d '\r' | tail -n 1)
  _chk_de=$(vdkv_sqlite3 "$_work_de" "PRAGMA integrity_check;" 2>/dev/null | tr -d '\r' | tail -n 1)

  if [ "$_chk_ce" != "ok" ] || [ "$_chk_de" != "ok" ]; then
    rm -rf "$_td"
    printf '{"ok":false,"error":"accounts_integrity_check_failed","ce":"%s","de":"%s"}\n' \
      "$(vdkv_json_escape "$_chk_ce")" "$(vdkv_json_escape "$_chk_de")"
    return 1
  fi

  _merged=$(printf '%s\n' "$_out" | tr -d '\r' | awk -F'|' '$1 == "MERGED" { print $2+0; exit }')
  vdkv_validate_uint "$_merged" || _merged="$_exp_cnt"

  _needs_reboot="false"
  if [ "$_dry_run" -eq 0 ] && [ "$_merged" -gt 0 ]; then
    mkdir -p "$VDKV_STAGING_DIR" || { rm -rf "$_td"; return 1; }
    # Keep staged copies for both multi-app accumulation and post-fs-data DE apply
    cp -f "$_work_ce" "$VDKV_STAGING_DIR/accounts_ce.db.tmp" && \
      mv -f "$VDKV_STAGING_DIR/accounts_ce.db.tmp" "$VDKV_STAGING_DIR/accounts_ce.db"
    cp -f "$_work_de" "$VDKV_STAGING_DIR/accounts_de.db.tmp" && \
      mv -f "$VDKV_STAGING_DIR/accounts_de.db.tmp" "$VDKV_STAGING_DIR/accounts_de.db"

    # Apply accounts_ce.db live (CE is only unlocked while booted); preserve 1000:1000 0660 system_data_file
    if command -v am >/dev/null 2>&1; then
      vdkv_run_android am force-stop "$_pkg" >/dev/null 2>&1 || true
    fi
    _ts=$(date +%Y%m%d_%H%M%S 2>/dev/null || printf 'bak')
    mkdir -p "$VDKV_TMP_DIR" 2>/dev/null || true
    cp -a "$VDKV_ACCOUNTS_CE_DB" "$VDKV_TMP_DIR/vdkv_rollback_ce_${_ts}.db" 2>/dev/null || \
      cp "$VDKV_ACCOUNTS_CE_DB" "$VDKV_TMP_DIR/vdkv_rollback_ce_${_ts}.db" 2>/dev/null || true
    cp -f "$_work_ce" "${VDKV_ACCOUNTS_CE_DB}.vdkv_new" || { rm -rf "$_td"; return 1; }
    rm -f "${VDKV_ACCOUNTS_CE_DB}-wal" "${VDKV_ACCOUNTS_CE_DB}-shm" "${VDKV_ACCOUNTS_CE_DB}-journal"
    mv -f "${VDKV_ACCOUNTS_CE_DB}.vdkv_new" "$VDKV_ACCOUNTS_CE_DB" || { rm -rf "$_td"; return 1; }
    vdkv_apply_perms "1000:1000" "0660" "u:object_r:system_data_file:s0" "$VDKV_ACCOUNTS_CE_DB"

    # Stage accounts_de.db for atomic post-fs-data apply
    kv_write_post_fs_script || { rm -rf "$_td"; return 1; }
    _needs_reboot="true"
  fi

  rm -rf "$_td"
  printf '{"ok":true,"package":"%s","old_uid":%s,"new_uid":%s,"accounts_merged":%s,"dry_run":%s,"needs_reboot":%s}\n' \
    "$_pkg" "$_old_uid" "$_new_uid" "$_merged" "$([ "$_dry_run" -eq 1 ] && printf true || printf false)" "$_needs_reboot"
  return 0
}

# =============================================================================
# 4. Android 14-17 SSAID ABX Binary XML Backup & Dual-Root Preserving Restore
# =============================================================================

# Update or insert <setting name="<uid>" value="<ssaid>" package="<pkg>" ... />
# inside decoded settings_ssaid.xml while preserving trailing <namespaceHashes /> UNTOUCHED!
# Works identically on both pretty-printed multi-line XML and minified single-line XML.
kv_update_ssaid_plain_xml() {
  _in_xml="$1"
  _out_xml="$2"
  _pkg="$3"
  _ssaid="$4"
  _new_uid="$5"

  vdkv_validate_pkg "$_pkg" || return 1
  kv_validate_ssaid "$_ssaid" || return 1
  vdkv_validate_uint "$_new_uid" || return 1
  [ -f "$_in_xml" ] || return 1

  awk -v pkg="$_pkg" -v ssaid="$_ssaid" -v nuid="$_new_uid" '
    function get_attr(tag, attr,    re_dq, re_sq, v) {
      re_dq = "[ \t\r\n]" attr "=\"[^\"]*\""
      re_sq = "[ \t\r\n]" attr "=\047[^\047]*\047"
      if (match(tag, re_dq)) {
        v = substr(tag, RSTART, RLENGTH)
        sub("^[ \t\r\n]*" attr "=\"", "", v)
        sub(/"$/, "", v)
        return v
      }
      if (match(tag, re_sq)) {
        v = substr(tag, RSTART, RLENGTH)
        sub("^[ \t\r\n]*" attr "=\047", "", v)
        sub(/\047$/, "", v)
        return v
      }
      return ""
    }
    function set_attr(tag, attr, val, add_if_missing,    re_dq, re_sq, pre, post) {
      re_dq = "[ \t\r\n]" attr "=\"[^\"]*\""
      re_sq = "[ \t\r\n]" attr "=\047[^\047]*\047"
      if (match(tag, re_dq)) {
        pre = substr(tag, 1, RSTART)
        post = substr(tag, RSTART + RLENGTH)
        return pre attr "=\"" val "\"" post
      }
      if (match(tag, re_sq)) {
        pre = substr(tag, 1, RSTART)
        post = substr(tag, RSTART + RLENGTH)
        return pre attr "=\"" val "\"" post
      }
      if (add_if_missing) {
        if (match(tag, /[ \t]*\/?>$/)) {
          pre = substr(tag, 1, RSTART - 1)
          post = substr(tag, RSTART)
          return pre " " attr "=\"" val "\"" post
        }
      }
      return tag
    }
    { doc = doc $0 "\n" }
    END {
      # Trim single extra trailing newline added by loop if input ended without newline
      end_pos = index(doc, "</settings>")
      if (end_pos == 0) {
        print "ERR: missing </settings>" > "/dev/stderr"
        exit 2
      }
      head = substr(doc, 1, end_pos - 1)
      # tail starts at </settings> and preserves <namespaceHashes /> byte-for-byte!
      tail = substr(doc, end_pos)

      out_head = ""
      rem = head
      max_id = 0
      found = 0

      while (match(rem, /<setting[ \t\r\n][^>]*>/)) {
        out_head = out_head substr(rem, 1, RSTART - 1)
        tag = substr(rem, RSTART, RLENGTH)
        rem = substr(rem, RSTART + RLENGTH)

        id_str = get_attr(tag, "id")
        if (id_str ~ /^[0-9]+$/) {
          id_num = id_str + 0
          if (id_num > max_id) max_id = id_num
        }

        cur_pkg = get_attr(tag, "package")
        if (cur_pkg == pkg) {
          tag = set_attr(tag, "name", nuid, 1)
          tag = set_attr(tag, "value", ssaid, 1)
          if (get_attr(tag, "defaultValue") != "" || index(tag, "defaultValue=") > 0) {
            tag = set_attr(tag, "defaultValue", ssaid, 0)
          }
          found = 1
        }
        out_head = out_head tag
      }
      out_head = out_head rem

      if (!found) {
        new_id = max_id + 1
        new_tag = "  <setting id=\"" new_id "\" name=\"" nuid "\" value=\"" ssaid "\" package=\"" pkg "\" defaultValue=\"" ssaid "\" defaultSysSet=\"false\" tag=\"null\" />\n"
        # Ensure clean newline separation before inserted element if head did not end with newline
        if (length(out_head) > 0 && substr(out_head, length(out_head), 1) != "\n") {
          new_tag = "\n" new_tag
        }
        out_head = out_head new_tag
      }

      printf "%s%s", out_head, tail
    }
  ' "$_in_xml" > "$_out_xml.tmp" || { rm -f "$_out_xml.tmp"; return 1; }

  mv -f "$_out_xml.tmp" "$_out_xml"
  return 0
}

kv_backup_ssaid() {
  _pkg="$1"
  _snap_dir="$2"

  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s"}\n' "$(vdkv_json_escape "$_pkg")"
    return 1
  fi
  if ! kv_validate_safe_path "$_snap_dir"; then
    printf '{"ok":false,"error":"invalid_path"}\n'
    return 1
  fi

  mkdir -p "$_snap_dir" || return 1
  _uid=$(vdkv_get_pkg_uid "$_pkg" 2>/dev/null || printf '0')
  vdkv_validate_uint "$_uid" || _uid=0

  if [ ! -f "$VDKV_SSAID_FILE" ]; then
    printf '{"ok":true,"package":"%s","old_uid":%s,"ssaid":null,"was_abx":false,"skipped":true}\n' "$_pkg" "$_uid"
    return 0
  fi

  _td=$(vdkv_mktemp_dir "vdkv_sbkp") || return 1
  _was_abx=$(vdkv_decode_ssaid_to_plain "$VDKV_SSAID_FILE" "$_td/ssaid.xml" 2>/dev/null || printf '')
  if [ -z "$_was_abx" ]; then
    rm -rf "$_td"
    printf '{"ok":false,"error":"ssaid_decode_failed"}\n'
    return 1
  fi

  _val=$(vdkv_extract_ssaid_from_plain "$_td/ssaid.xml" "$_pkg" 2>/dev/null || true)
  rm -rf "$_td"

  _abx_bool="false"
  [ "$_was_abx" = "1" ] && _abx_bool="true"
  _now=$(kv_utc_now)

  if [ -n "$_val" ]; then
    cat > "$_snap_dir/ssaid.json.tmp" <<EOF
{
  "package": "$_pkg",
  "old_uid": $_uid,
  "ssaid": "$(vdkv_json_escape "$_val")",
  "was_abx": $_abx_bool,
  "created_utc": "$_now"
}
EOF
    mv -f "$_snap_dir/ssaid.json.tmp" "$_snap_dir/ssaid.json"
    printf '{"ok":true,"package":"%s","old_uid":%s,"ssaid":"%s","was_abx":%s}\n' \
      "$_pkg" "$_uid" "$(vdkv_json_escape "$_val")" "$_abx_bool"
  else
    rm -f "$_snap_dir/ssaid.json"
    printf '{"ok":true,"package":"%s","old_uid":%s,"ssaid":null,"was_abx":%s,"skipped":true}\n' \
      "$_pkg" "$_uid" "$_abx_bool"
  fi
  return 0
}

kv_restore_ssaid() {
  _pkg=""
  _snap_dir=""
  _new_uid=""
  _dry_run=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run) _dry_run=1 ;;
      --new-uid) shift; _new_uid="$1" ;;
      *)
        if [ -z "$_pkg" ]; then _pkg="$1"
        elif [ -z "$_snap_dir" ]; then _snap_dir="$1"
        elif [ -z "$_new_uid" ]; then _new_uid="$1"
        fi
        ;;
    esac
    shift
  done

  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s"}\n' "$(vdkv_json_escape "$_pkg")"
    return 1
  fi
  if ! kv_validate_safe_path "$_snap_dir"; then
    printf '{"ok":false,"error":"invalid_path"}\n'
    return 1
  fi

  _ssaid_json="$_snap_dir/ssaid.json"
  if [ ! -f "$_ssaid_json" ]; then
    printf '{"ok":true,"package":"%s","ssaid_updated":false,"needs_reboot":false,"skipped":true}\n' "$_pkg"
    return 0
  fi

  _ssaid_val=$(kv_read_json_str "$_ssaid_json" "ssaid" 2>/dev/null || true)
  if ! kv_validate_ssaid "$_ssaid_val"; then
    printf '{"ok":false,"error":"invalid_ssaid_value","package":"%s"}\n' "$_pkg"
    return 1
  fi

  if ! vdkv_validate_uint "$_new_uid"; then
    _new_uid=$(vdkv_get_pkg_uid "$_pkg" 2>/dev/null || true)
  fi
  if ! vdkv_validate_uint "$_new_uid"; then
    printf '{"ok":false,"error":"package_not_installed","package":"%s"}\n' "$_pkg"
    return 1
  fi

  if [ ! -f "$VDKV_SSAID_FILE" ] && [ ! -f "$VDKV_STAGING_DIR/settings_ssaid_plain.xml" ]; then
    printf '{"ok":false,"error":"live_ssaid_missing"}\n'
    return 1
  fi

  _td=$(vdkv_mktemp_dir "vdkv_srst") || return 1
  _was_abx="0"
  if [ -f "$VDKV_STAGING_DIR/settings_ssaid_plain.xml" ]; then
    cp -f "$VDKV_STAGING_DIR/settings_ssaid_plain.xml" "$_td/in.xml" || { rm -rf "$_td"; return 1; }
    [ -f "$VDKV_STAGING_DIR/.ssaid_was_abx" ] && _was_abx=$(cat "$VDKV_STAGING_DIR/.ssaid_was_abx" 2>/dev/null | tr -dc '01')
  else
    _was_abx=$(vdkv_decode_ssaid_to_plain "$VDKV_SSAID_FILE" "$_td/in.xml" 2>/dev/null || printf '')
    if [ -z "$_was_abx" ]; then
      rm -rf "$_td"
      printf '{"ok":false,"error":"ssaid_decode_failed"}\n'
      return 1
    fi
  fi

  if ! kv_update_ssaid_plain_xml "$_td/in.xml" "$_td/out.xml" "$_pkg" "$_ssaid_val" "$_new_uid"; then
    rm -rf "$_td"
    printf '{"ok":false,"error":"ssaid_xml_update_failed","package":"%s"}\n' "$_pkg"
    return 1
  fi

  # Verify updated SSAID parses back cleanly
  _verify_val=$(vdkv_extract_ssaid_from_plain "$_td/out.xml" "$_pkg" 2>/dev/null || true)
  if [ "$_verify_val" != "$_ssaid_val" ]; then
    rm -rf "$_td"
    printf '{"ok":false,"error":"ssaid_verify_failed","package":"%s"}\n' "$_pkg"
    return 1
  fi

  _needs_reboot="false"
  if [ "$_dry_run" -eq 0 ]; then
    mkdir -p "$VDKV_STAGING_DIR" || { rm -rf "$_td"; return 1; }
    cp -f "$_td/out.xml" "$VDKV_STAGING_DIR/settings_ssaid_plain.xml.tmp" && \
      mv -f "$VDKV_STAGING_DIR/settings_ssaid_plain.xml.tmp" "$VDKV_STAGING_DIR/settings_ssaid_plain.xml"
    printf '%s\n' "$_was_abx" > "$VDKV_STAGING_DIR/.ssaid_was_abx"

    if [ "$_was_abx" = "1" ]; then
      if ! vdkv_xml2abx "$VDKV_STAGING_DIR/settings_ssaid_plain.xml" "$VDKV_STAGING_DIR/settings_ssaid.xml.tmp" >/dev/null 2>&1; then
        rm -f "$VDKV_STAGING_DIR/settings_ssaid.xml.tmp"
        rm -rf "$_td"
        printf '{"ok":false,"error":"xml2abx_failed"}\n'
        return 1
      fi
      mv -f "$VDKV_STAGING_DIR/settings_ssaid.xml.tmp" "$VDKV_STAGING_DIR/settings_ssaid.xml"
    else
      cp -f "$VDKV_STAGING_DIR/settings_ssaid_plain.xml" "$VDKV_STAGING_DIR/settings_ssaid.xml.tmp" && \
        mv -f "$VDKV_STAGING_DIR/settings_ssaid.xml.tmp" "$VDKV_STAGING_DIR/settings_ssaid.xml"
    fi

    kv_write_post_fs_script || { rm -rf "$_td"; return 1; }
    _needs_reboot="true"
  fi

  rm -rf "$_td"
  printf '{"ok":true,"package":"%s","new_uid":%s,"ssaid_updated":true,"ssaid_value":"%s","was_abx":%s,"dry_run":%s,"needs_reboot":%s}\n' \
    "$_pkg" "$_new_uid" "$(vdkv_json_escape "$_ssaid_val")" \
    "$([ "$_was_abx" = "1" ] && printf true || printf false)" \
    "$([ "$_dry_run" -eq 1 ] && printf true || printf false)" \
    "$_needs_reboot"
  return 0
}

# =============================================================================
# 5. Atomic One-Shot Post-FS-Data Apply Script (Runs BEFORE service.sh & System)
# =============================================================================

kv_write_post_fs_script() {
  mkdir -p "$VDKV_POST_FS_DIR" "$VDKV_STAGING_DIR" || return 1
  _tmp="${VDKV_POST_FS_SCRIPT}.tmp.$$"

  cat > "$_tmp" <<EOF
#!/system/bin/sh
# One-shot atomic apply script generated by VD-KeyVault (self-deletes after execution).
# Runs in post-fs-data BEFORE OhMyKeymint service.sh and BEFORE Android AccountManager/Settings load.

STAGING="${VDKV_STAGING_DIR}"
LOG="${VDKV_TMP_DIR}/vdkv_apply.log"
ROLLBACK="${VDKV_TMP_DIR}/vdkv_rollback_\$(date +%Y%m%d_%H%M%S 2>/dev/null || echo boot)"
ACCOUNTS_DE="${VDKV_ACCOUNTS_DE_DB}"
SSAID_FILE="${VDKV_SSAID_FILE}"
OMK_DIR="${VDKV_OMK_DIR}"
OMK_DATA_DIR="${VDKV_OMK_DATA_DIR}"
OMK_KEYMASTER_DB="${VDKV_OMK_KEYMASTER_DB}"

mkdir -p "\$ROLLBACK" "${VDKV_TMP_DIR}" 2>/dev/null || true
exec >"\$LOG" 2>&1
echo "[*] VD-KeyVault post-fs-data apply started: \$(date 2>/dev/null)"

if [ -f "\$STAGING/accounts_de.db" ]; then
  cp -a "\$ACCOUNTS_DE" "\$ROLLBACK/accounts_de.db" 2>/dev/null || cp "\$ACCOUNTS_DE" "\$ROLLBACK/accounts_de.db" 2>/dev/null || true
  rm -f "\${ACCOUNTS_DE}-wal" "\${ACCOUNTS_DE}-shm" "\${ACCOUNTS_DE}-journal"
  mv -f "\$STAGING/accounts_de.db" "\$ACCOUNTS_DE"
  chown 1000:1000 "\$ACCOUNTS_DE" 2>/dev/null || true
  chmod 0660 "\$ACCOUNTS_DE" 2>/dev/null || true
  chcon u:object_r:system_data_file:s0 "\$ACCOUNTS_DE" 2>/dev/null || restorecon "\$ACCOUNTS_DE" 2>/dev/null || true
  echo "[+] Applied accounts_de.db"
fi

if [ -f "\$STAGING/settings_ssaid.xml" ]; then
  cp -a "\$SSAID_FILE" "\$ROLLBACK/settings_ssaid.xml" 2>/dev/null || cp "\$SSAID_FILE" "\$ROLLBACK/settings_ssaid.xml" 2>/dev/null || true
  mv -f "\$STAGING/settings_ssaid.xml" "\$SSAID_FILE"
  chown 1000:1000 "\$SSAID_FILE" 2>/dev/null || true
  chmod 0600 "\$SSAID_FILE" 2>/dev/null || true
  chcon u:object_r:system_data_file:s0 "\$SSAID_FILE" 2>/dev/null || restorecon "\$SSAID_FILE" 2>/dev/null || true
  echo "[+] Applied settings_ssaid.xml"
fi

if [ -f "\$STAGING/keymaster.db" ]; then
  mkdir -p "\$OMK_DATA_DIR"
  cp -a "\$OMK_KEYMASTER_DB" "\$ROLLBACK/keymaster.db" 2>/dev/null || cp "\$OMK_KEYMASTER_DB" "\$ROLLBACK/keymaster.db" 2>/dev/null || true
  rm -f "\${OMK_KEYMASTER_DB}-wal" "\${OMK_KEYMASTER_DB}-shm" "\${OMK_KEYMASTER_DB}-journal" "\${OMK_DIR}/crash_count"
  mv -f "\$STAGING/keymaster.db" "\$OMK_KEYMASTER_DB"
  chown 1017:1017 "\$OMK_DATA_DIR" "\$OMK_KEYMASTER_DB" 2>/dev/null || true
  chmod 0770 "\$OMK_DATA_DIR" 2>/dev/null || true
  chmod 0600 "\$OMK_KEYMASTER_DB" 2>/dev/null || true
  chcon u:object_r:keystore_data_file:s0 "\$OMK_KEYMASTER_DB" 2>/dev/null || restorecon "\$OMK_KEYMASTER_DB" 2>/dev/null || true
  echo "[+] Applied OhMyKeymint keymaster.db cleanly before service.sh"
fi

rm -rf "\$STAGING"
echo "[*] Cleaning up one-shot script: \$0"
rm -f "\$0"
echo "[+] VD-KeyVault post-fs-data apply finished cleanly."
exit 0
EOF

  mv -f "$_tmp" "$VDKV_POST_FS_SCRIPT" || { rm -f "$_tmp"; return 1; }
  chmod 0755 "$VDKV_POST_FS_SCRIPT" 2>/dev/null || true
  return 0
}

kv_staging_status() {
  _script="false"; [ -f "$VDKV_POST_FS_SCRIPT" ] && _script="true"
  _km="false"; [ -f "$VDKV_STAGING_DIR/keymaster.db" ] && _km="true"
  _ade="false"; [ -f "$VDKV_STAGING_DIR/accounts_de.db" ] && _ade="true"
  _ss="false"; [ -f "$VDKV_STAGING_DIR/settings_ssaid.xml" ] && _ss="true"
  _need="false"
  if [ "$_script" = "true" ] || [ "$_km" = "true" ] || [ "$_ade" = "true" ] || [ "$_ss" = "true" ]; then
    _need="true"
  fi
  _log_tail=""
  if [ -r "$VDKV_TMP_DIR/vdkv_apply.log" ]; then
    _log_tail=$(tail -n 20 "$VDKV_TMP_DIR/vdkv_apply.log" 2>/dev/null || true)
  fi
  printf '{"ok":true,"needs_reboot":%s,"post_fs_script_exists":%s,"post_fs_script":"%s","staged_keymaster":%s,"staged_accounts_de":%s,"staged_ssaid":%s,"apply_log_tail":"%s"}\n' \
    "$_need" "$_script" "$(vdkv_json_escape "$VDKV_POST_FS_SCRIPT")" "$_km" "$_ade" "$_ss" "$(vdkv_json_escape "$_log_tail")"
}

kv_clear_staging() {
  rm -rf "$VDKV_STAGING_DIR"
  rm -f "$VDKV_POST_FS_SCRIPT"
  printf '{"ok":true,"cleared":true}\n'
}

# =============================================================================
# 6. Unified Per-App Backup & Restore Orchestrators (for vdkv-backup.sh & CLI)
# =============================================================================

kv_backup_app() {
  _pkg=""
  _snap_dir=""
  _backup_root=""
  _do_ks=1
  _do_accts=1
  _do_ssaid=1

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --keystore) shift; _do_ks="${1:-1}" ;;
      --accounts) shift; _do_accts="${1:-1}" ;;
      --ssaid)    shift; _do_ssaid="${1:-1}" ;;
      --backup-root) shift; _backup_root="$1" ;;
      *)
        if [ -z "$_pkg" ]; then _pkg="$1"
        elif [ -z "$_snap_dir" ]; then _snap_dir="$1"
        elif [ -z "$_backup_root" ]; then _backup_root="$1"
        fi
        ;;
    esac
    shift
  done

  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s"}\n' "$(vdkv_json_escape "$_pkg")"
    return 1
  fi
  _backup_root=$(kv_infer_backup_root "$_snap_dir" "$_backup_root")
  if ! kv_validate_safe_path "$_snap_dir" || ! kv_validate_safe_path "$_backup_root"; then
    printf '{"ok":false,"error":"invalid_path"}\n'
    return 1
  fi

  _uid=$(vdkv_get_pkg_uid "$_pkg" 2>/dev/null || printf '0')
  vdkv_validate_uint "$_uid" || _uid=0

  _k_cnt=0; _b_cnt=0; _s_cnt=0; _v_upd="false"
  if [ "$_do_ks" = "1" ]; then
    _kres=$(kv_backup_keystore "$_pkg" "$_snap_dir" "$_backup_root") || { printf '%s\n' "$_kres"; return 1; }
    _k_cnt=$(kv_read_json_uint "$_snap_dir/omk_meta.json" "keystore_entries" 2>/dev/null || printf '0')
    _b_cnt=$(kv_read_json_uint "$_snap_dir/omk_meta.json" "blob_entries" 2>/dev/null || printf '0')
    _s_cnt=$(kv_read_json_uint "$_snap_dir/omk_meta.json" "super_encrypted_entries" 2>/dev/null || printf '0')
    case "$_kres" in *'"vault_updated":true'*) _v_upd="true" ;; esac
  fi

  _a_cnt=0
  if [ "$_do_accts" = "1" ]; then
    _ares=$(kv_backup_accounts "$_pkg" "$_snap_dir") || { printf '%s\n' "$_ares"; return 1; }
    _a_cnt=$(kv_read_json_uint "$_snap_dir/accounts_meta.json" "account_count" 2>/dev/null || printf '0')
  fi

  _ssaid_json="null"
  if [ "$_do_ssaid" = "1" ]; then
    _sres=$(kv_backup_ssaid "$_pkg" "$_snap_dir") || { printf '%s\n' "$_sres"; return 1; }
    if [ -f "$_snap_dir/ssaid.json" ]; then
      _sv=$(kv_read_json_str "$_snap_dir/ssaid.json" "ssaid" 2>/dev/null || true)
      [ -n "$_sv" ] && _ssaid_json="\"$(vdkv_json_escape "$_sv")\""
    fi
  fi

  printf '{"ok":true,"package":"%s","uid":%s,"keystore_entries":%s,"blob_entries":%s,"super_encrypted_entries":%s,"account_entries":%s,"ssaid":%s,"vault_updated":%s}\n' \
    "$_pkg" "$_uid" "$_k_cnt" "$_b_cnt" "$_s_cnt" "$_a_cnt" "$_ssaid_json" "$_v_upd"
  return 0
}

kv_restore_app() {
  _pkg=""
  _snap_dir=""
  _backup_root=""
  _do_ks=1
  _do_accts=1
  _do_ssaid=1
  _old_uid=""
  _new_uid=""
  _dry_run=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --keystore) shift; _do_ks="${1:-1}" ;;
      --accounts) shift; _do_accts="${1:-1}" ;;
      --ssaid)    shift; _do_ssaid="${1:-1}" ;;
      --backup-root) shift; _backup_root="$1" ;;
      --old-uid)  shift; _old_uid="$1" ;;
      --new-uid)  shift; _new_uid="$1" ;;
      --dry-run)  _dry_run=1 ;;
      *)
        if [ -z "$_pkg" ]; then _pkg="$1"
        elif [ -z "$_snap_dir" ]; then _snap_dir="$1"
        elif [ -z "$_backup_root" ]; then _backup_root="$1"
        fi
        ;;
    esac
    shift
  done

  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s"}\n' "$(vdkv_json_escape "$_pkg")"
    return 1
  fi
  _backup_root=$(kv_infer_backup_root "$_snap_dir" "$_backup_root")
  if ! kv_validate_safe_path "$_snap_dir" || ! kv_validate_safe_path "$_backup_root"; then
    printf '{"ok":false,"error":"invalid_path"}\n'
    return 1
  fi

  _old_uid=$(kv_resolve_old_uid "$_snap_dir" "$_old_uid" 2>/dev/null || printf '0')
  vdkv_validate_uint "$_old_uid" || _old_uid=0
  if ! vdkv_validate_uint "$_new_uid"; then
    _new_uid=$(vdkv_get_pkg_uid "$_pkg" 2>/dev/null || true)
  fi
  if ! vdkv_validate_uint "$_new_uid"; then
    printf '{"ok":false,"error":"package_not_installed","package":"%s"}\n' "$_pkg"
    return 1
  fi

  _dry_flag=""
  [ "$_dry_run" -eq 1 ] && _dry_flag="--dry-run"

  _cross="false"
  _k_cnt=0; _b_cnt=0; _a_cnt=0
  _ssaid_upd="false"; _ssaid_val_json="null"
  _needs_reboot="false"

  if [ "$_do_ks" = "1" ]; then
    # shellcheck disable=SC2086
    _kres=$(kv_restore_keystore "$_pkg" "$_snap_dir" "$_backup_root" "$_new_uid" $_dry_flag) || { printf '%s\n' "$_kres"; return 1; }
    case "$_kres" in *'"cross_format":true'*) _cross="true" ;; esac
    case "$_kres" in *'"needs_reboot":true'*) _needs_reboot="true" ;; esac
    _k_cnt=$(printf '%s' "$_kres" | sed -n 's/.*"keystore_merged":\([0-9]*\).*/\1/p')
    _b_cnt=$(printf '%s' "$_kres" | sed -n 's/.*"blobs_merged":\([0-9]*\).*/\1/p')
    vdkv_validate_uint "$_k_cnt" || _k_cnt=0
    vdkv_validate_uint "$_b_cnt" || _b_cnt=0
  fi

  if [ "$_do_accts" = "1" ]; then
    # shellcheck disable=SC2086
    _ares=$(kv_restore_accounts "$_pkg" "$_snap_dir" "$_old_uid" "$_new_uid" $_dry_flag) || { printf '%s\n' "$_ares"; return 1; }
    case "$_ares" in *'"needs_reboot":true'*) _needs_reboot="true" ;; esac
    _a_cnt=$(printf '%s' "$_ares" | sed -n 's/.*"accounts_merged":\([0-9]*\).*/\1/p')
    vdkv_validate_uint "$_a_cnt" || _a_cnt=0
  fi

  if [ "$_do_ssaid" = "1" ]; then
    # shellcheck disable=SC2086
    _sres=$(kv_restore_ssaid "$_pkg" "$_snap_dir" "$_new_uid" $_dry_flag) || { printf '%s\n' "$_sres"; return 1; }
    case "$_sres" in *'"needs_reboot":true'*) _needs_reboot="true" ;; esac
    case "$_sres" in *'"ssaid_updated":true'*)
      _ssaid_upd="true"
      _sv=$(printf '%s' "$_sres" | sed -n 's/.*"ssaid_value":"\([^"]*\)".*/\1/p')
      [ -n "$_sv" ] && _ssaid_val_json="\"$(vdkv_json_escape "$_sv")\""
      ;;
    esac
  fi

  printf '{"ok":true,"package":"%s","old_uid":%s,"new_uid":%s,"cross_format":%s,"keystore_merged":%s,"blobs_merged":%s,"accounts_merged":%s,"ssaid_updated":%s,"ssaid_value":%s,"dry_run":%s,"needs_reboot":%s,"post_fs_script":"%s"}\n' \
    "$_pkg" "$_old_uid" "$_new_uid" "$_cross" "$_k_cnt" "$_b_cnt" "$_a_cnt" "$_ssaid_upd" "$_ssaid_val_json" \
    "$([ "$_dry_run" -eq 1 ] && printf true || printf false)" "$_needs_reboot" "$(vdkv_json_escape "$VDKV_POST_FS_SCRIPT")"
  return 0
}

vdkv_keyvault_main() {
  _cmd="${1:-}"
  [ -n "$_cmd" ] && shift
  case "$_cmd" in
    backup-vault|kv_backup_vault)        kv_backup_vault "$@" ;;
    restore-vault|kv_restore_vault)      kv_restore_vault "$@" ;;
    vault-status|kv_vault_status)        kv_vault_status "$@" ;;
    backup-keystore|kv_backup_keystore)  kv_backup_keystore "$@" ;;
    restore-keystore|kv_restore_keystore) kv_restore_keystore "$@" ;;
    backup-accounts|kv_backup_accounts)  kv_backup_accounts "$@" ;;
    restore-accounts|kv_restore_accounts) kv_restore_accounts "$@" ;;
    backup-ssaid|kv_backup_ssaid)        kv_backup_ssaid "$@" ;;
    restore-ssaid|kv_restore_ssaid)      kv_restore_ssaid "$@" ;;
    backup-app|kv_backup_app)            kv_backup_app "$@" ;;
    restore-app|kv_restore_app)          kv_restore_app "$@" ;;
    staging-status|kv_staging_status)    kv_staging_status "$@" ;;
    clear-staging|kv_clear_staging)      kv_clear_staging "$@" ;;
    *)
      printf '{"ok":false,"error":"unknown_command","usage":"vdkv-keyvault.sh <backup-vault|restore-vault|vault-status|backup-keystore|restore-keystore|backup-accounts|restore-accounts|backup-ssaid|restore-ssaid|backup-app|restore-app|staging-status|clear-staging> [args]"}\n'
      return 1
      ;;
  esac
}

if [ "${VDKV_KV_LIB_ONLY:-0}" != "1" ]; then
  case "$(basename -- "$0" 2>/dev/null)" in
    vdkv-keyvault.sh)
      vdkv_keyvault_main "$@"
      exit $?
      ;;
  esac
fi
