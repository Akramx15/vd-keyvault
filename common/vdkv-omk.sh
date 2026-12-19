#!/system/bin/sh
# VD-KeyVault — On-Device OhMyKeymint + Vector Scope + Readiness Inspector Engine
# 100% POSIX / Android mksh compatible (zero Python dependency on Android).
# Can be sourced as a library or invoked directly as a JSON CLI.

# --- Environment-overridable paths (defaults match Android 14-17 + KernelSU) ---
vdkv_omk_init_env() {
  if [ -z "${VDKV_MODDIR:-}" ]; then
    if [ -n "${MODDIR:-}" ]; then
      VDKV_MODDIR="$MODDIR"
    else
      _self_dir=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
      case "$_self_dir" in
        */common) VDKV_MODDIR="${_self_dir%/common}" ;;
        *)        VDKV_MODDIR="/data/adb/modules/vd_keyvault" ;;
      esac
    fi
  fi
  VDKV_BIN_DIR="${VDKV_BIN_DIR:-$VDKV_MODDIR/bin/arm64-v8a}"
  VDKV_LIB_DIR="${VDKV_LIB_DIR:-$VDKV_BIN_DIR/lib}"

  VDKV_STATE_DIR="${VDKV_STATE_DIR:-/data/adb/vdkv}"
  VDKV_STAGING_DIR="${VDKV_STAGING_DIR:-$VDKV_STATE_DIR/staging}"
  VDKV_POST_FS_DIR="${VDKV_POST_FS_DIR:-/data/adb/post-fs-data.d}"
  VDKV_POST_FS_SCRIPT="${VDKV_POST_FS_SCRIPT:-$VDKV_POST_FS_DIR/99-vdkv-apply.sh}"
  VDKV_TMP_DIR="${VDKV_TMP_DIR:-/data/local/tmp}"

  VDKV_OMK_DIR="${VDKV_OMK_DIR:-/data/misc/keystore/omk}"
  VDKV_OMK_DATA_DIR="${VDKV_OMK_DATA_DIR:-$VDKV_OMK_DIR/data}"
  VDKV_OMK_KEYMASTER_DB="${VDKV_OMK_KEYMASTER_DB:-$VDKV_OMK_DATA_DIR/keymaster.db}"
  VDKV_OMK_STATE_DIR="${VDKV_OMK_STATE_DIR:-/data/adb/omk}"
  if [ -z "${VDKV_OMK_MOD_DIR:-}" ]; then
    if [ -d "/data/adb/modules/oh_my_keymint" ]; then
      VDKV_OMK_MOD_DIR="/data/adb/modules/oh_my_keymint"
    elif [ -d "/data/adb/modules/ohmykeymint" ]; then
      VDKV_OMK_MOD_DIR="/data/adb/modules/ohmykeymint"
    else
      VDKV_OMK_MOD_DIR="/data/adb/modules/oh_my_keymint"
    fi
  fi
  VDKV_PROC_DIR="${VDKV_PROC_DIR:-/proc}"
  VDKV_BOOT_ID_FILE="${VDKV_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"

  VDKV_SYS_KEYSTORE_DB="${VDKV_SYS_KEYSTORE_DB:-/data/misc/keystore/persistent.sqlite}"
  VDKV_ACCOUNTS_CE_DB="${VDKV_ACCOUNTS_CE_DB:-/data/system_ce/0/accounts_ce.db}"
  VDKV_ACCOUNTS_DE_DB="${VDKV_ACCOUNTS_DE_DB:-/data/system_de/0/accounts_de.db}"
  VDKV_SSAID_FILE="${VDKV_SSAID_FILE:-/data/system/users/0/settings_ssaid.xml}"
  VDKV_PACKAGES_LIST="${VDKV_PACKAGES_LIST:-/data/system/packages.list}"

  VDKV_VECTOR_CLI="${VDKV_VECTOR_CLI:-/data/adb/lspd/cli}"
  VDKV_VECTOR_MOD_PKG="${VDKV_VECTOR_MOD_PKG:-com.akram.portablekeystore}"

  # ASCII Unit Separator (0x1F) for unambiguous SQLite field splitting
  VDKV_US=$(printf '\037')
}

vdkv_omk_init_env

# --- Binary wrappers (isolate bundled LD_LIBRARY_PATH from /system/bin) ---
vdkv_run_android() {
  if [ -x "/system/bin/env" ]; then
    /system/bin/env -u LD_LIBRARY_PATH -u LD_PRELOAD "$@"
  else
    "$@"
  fi
}

vdkv_sqlite3() {
  if [ -n "${VDKV_SQLITE3:-}" ]; then
    "$VDKV_SQLITE3" "$@"
  elif [ -x "$VDKV_BIN_DIR/sqlite3" ]; then
    LD_LIBRARY_PATH="$VDKV_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$VDKV_BIN_DIR/sqlite3" "$@"
  else
    sqlite3 "$@"
  fi
}

vdkv_abx2xml() {
  if [ -n "${VDKV_ABX2XML:-}" ]; then
    "$VDKV_ABX2XML" "$@"
  elif [ -x "/system/bin/abx2xml" ]; then
    vdkv_run_android /system/bin/abx2xml "$@"
  elif [ -x "$VDKV_BIN_DIR/abx2xml" ]; then
    "$VDKV_BIN_DIR/abx2xml" "$@"
  else
    abx2xml "$@"
  fi
}

vdkv_xml2abx() {
  if [ -n "${VDKV_XML2ABX:-}" ]; then
    "$VDKV_XML2ABX" "$@"
  elif [ -x "/system/bin/xml2abx" ]; then
    vdkv_run_android /system/bin/xml2abx "$@"
  elif [ -x "$VDKV_BIN_DIR/xml2abx" ]; then
    "$VDKV_BIN_DIR/xml2abx" "$@"
  else
    xml2abx "$@"
  fi
}

# --- Input Validation & Escaping ---
# Strict package name validator: ^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+$
vdkv_validate_pkg() {
  _p="$1"
  [ -n "$_p" ] || return 1
  case "$_p" in
    [abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ]*) ;;
    *) return 1 ;;
  esac
  case "$_p" in
    *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.]*) return 1 ;;
    *..*|*.) return 1 ;;
    *.*) return 0 ;;
    *) return 1 ;;
  esac
}

vdkv_validate_uint() {
  case "$1" in
    ""|*[!0123456789]*) return 1 ;;
    *) return 0 ;;
  esac
}

vdkv_json_escape() {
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

vdkv_sql_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"
}

vdkv_json_string_array_from_lines() {
  awk '
    BEGIN { printf "["; first = 1 }
    NF > 0 {
      s = $0
      gsub(/\\/, "\\\\", s)
      gsub(/"/, "\\\"", s)
      gsub(/\r/, "", s)
      if (!first) printf ","
      printf "\"%s\"", s
      first = 0
    }
    END { printf "]" }
  '
}

vdkv_sha256() {
  _f="$1"
  [ -f "$_f" ] || return 1
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$_f" 2>/dev/null | awk '{print $1}'
  elif [ -x "$VDKV_BIN_DIR/openssl" ]; then
    LD_LIBRARY_PATH="$VDKV_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
      "$VDKV_BIN_DIR/openssl" dgst -sha256 "$_f" 2>/dev/null | awk '{print $NF}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$_f" 2>/dev/null | awk '{print $NF}'
  else
    cksum "$_f" 2>/dev/null | awk '{print $1 "-" $2}'
  fi
}

vdkv_is_root() {
  [ "$(id -u 2>/dev/null)" = "0" ]
}

vdkv_apply_perms() {
  _owner="$1"
  _mode="$2"
  _ctx="$3"
  _target="$4"
  [ -e "$_target" ] || return 0
  chmod "$_mode" "$_target" 2>/dev/null || true
  if vdkv_is_root && [ "${VDKV_DRY_OWNERSHIP:-0}" != "1" ]; then
    chown "$_owner" "$_target" 2>/dev/null || true
    if [ -n "$_ctx" ]; then
      chcon "$_ctx" "$_target" 2>/dev/null || restorecon "$_target" 2>/dev/null || true
    else
      restorecon "$_target" 2>/dev/null || true
    fi
  fi
}

vdkv_mktemp_dir() {
  _prefix="${1:-vdkv_work}"
  mkdir -p "$VDKV_TMP_DIR" 2>/dev/null || true
  _base="$VDKV_TMP_DIR/${_prefix}_$$"
  _i=0
  while :; do
    _cand="${_base}_${_i}"
    if mkdir "$_cand" 2>/dev/null; then
      printf '%s\n' "$_cand"
      return 0
    fi
    _i=$((_i + 1))
    [ "$_i" -lt 200 ] || return 1
  done
}

# Lock-safe, WAL-aware snapshot of a live SQLite DB into a clean standalone file.
# Never modifies the source DB or leaves stray WAL/SHM files next to it.
vdkv_sqlite_snapshot() {
  _src="$1"
  _dst="$2"
  [ -f "$_src" ] || return 1
  rm -f "$_dst" "${_dst}-wal" "${_dst}-shm" "${_dst}-journal"

  # Copy live DB + WAL/SHM to private staging copy first so we never lock live daemons
  _snap_tmp="${_dst}.rawcopy"
  rm -f "$_snap_tmp" "${_snap_tmp}-wal" "${_snap_tmp}-shm"
  cp "$_src" "$_snap_tmp" 2>/dev/null || return 1
  [ -f "${_src}-wal" ] && cp "${_src}-wal" "${_snap_tmp}-wal" 2>/dev/null || true
  [ -f "${_src}-shm" ] && cp "${_src}-shm" "${_snap_tmp}-shm" 2>/dev/null || true

  _dst_sql=$(printf '%s' "$_dst" | sed "s/'/''/g")
  if vdkv_sqlite3 "$_snap_tmp" ".timeout 3000" ".backup '${_dst_sql}'" >/dev/null 2>&1 && [ -f "$_dst" ]; then
    rm -f "$_snap_tmp" "${_snap_tmp}-wal" "${_snap_tmp}-shm"
    return 0
  fi

  # Fallback: direct online backup from source in readonly mode
  rm -f "$_snap_tmp" "${_snap_tmp}-wal" "${_snap_tmp}-shm"
  if vdkv_sqlite3 -readonly "$_src" ".timeout 3000" ".backup '${_dst_sql}'" >/dev/null 2>&1 && [ -f "$_dst" ]; then
    return 0
  fi
  cp "$_src" "$_dst" 2>/dev/null
}

# Detect Android Binary XML (ABX) magic header: 0x41 0x42 0x58 0x00 ("ABX\0")
vdkv_is_abx_file() {
  _f="$1"
  [ -f "$_f" ] || return 1
  _magic=""
  if command -v od >/dev/null 2>&1; then
    _magic=$(dd if="$_f" bs=1 count=4 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n\r\t')
  elif command -v hexdump >/dev/null 2>&1; then
    _magic=$(hexdump -n 4 -e '4/1 "%02x"' "$_f" 2>/dev/null | tr -d ' \n\r\t')
  fi
  [ "$_magic" = "41425800" ]
}

vdkv_get_pkg_uid() {
  _pkg="$1"
  vdkv_validate_pkg "$_pkg" || return 1
  if [ -r "$VDKV_PACKAGES_LIST" ]; then
    _u=$(awk -v p="$_pkg" '$1 == p && $2 ~ /^[0-9]+$/ { print $2; exit }' "$VDKV_PACKAGES_LIST" 2>/dev/null)
    if vdkv_validate_uint "$_u"; then
      printf '%s\n' "$_u"
      return 0
    fi
  fi
  if command -v pm >/dev/null 2>&1; then
    _u=$(vdkv_run_android pm list packages -U "$_pkg" 2>/dev/null | awk -v p="$_pkg" '
      {
        pkg = ""; uid = ""
        for (i = 1; i <= NF; i++) {
          if (substr($i, 1, 8) == "package:") pkg = substr($i, 9)
          if (substr($i, 1, 4) == "uid:") uid = substr($i, 5)
        }
        if (pkg == p && uid ~ /^[0-9]+$/) { print uid; exit }
      }
    ')
    if vdkv_validate_uint "$_u"; then
      printf '%s\n' "$_u"
      return 0
    fi
  fi
  return 1
}

# Discover AccountManager authenticator types registered by <pkg> via `dumpsys account`
# Always outputs <pkg> itself first as fallback.
vdkv_discover_account_types() {
  _pkg="$1"
  vdkv_validate_pkg "$_pkg" || return 1
  {
    printf '%s\n' "$_pkg"
    if [ -n "${VDKV_DUMPSYS_ACCOUNT_FILE:-}" ] && [ -r "$VDKV_DUMPSYS_ACCOUNT_FILE" ]; then
      cat "$VDKV_DUMPSYS_ACCOUNT_FILE"
    elif command -v dumpsys >/dev/null 2>&1; then
      vdkv_run_android dumpsys account 2>/dev/null || true
    fi
  } | awk -v pkg="$_pkg" '
    NR == 1 {
      seen[$0] = 1
      print $0
      next
    }
    index($0, "AuthenticatorDescription") > 0 && index($0, "ComponentInfo{" pkg "/") > 0 {
      if (match($0, /type=[^}, \t\r\n]+/)) {
        t = substr($0, RSTART + 5, RLENGTH - 5)
        if (t != "" && !(t in seen)) {
          seen[t] = 1
          print t
        }
      }
    }
  '
}

# Decode settings_ssaid.xml (ABX or plain) into output plain XML path.
# Prints "1" if input was ABX, "0" if plain XML.
vdkv_decode_ssaid_to_plain() {
  _src="$1"
  _dst_plain="$2"
  [ -f "$_src" ] || return 1
  if vdkv_is_abx_file "$_src"; then
    vdkv_abx2xml "$_src" "$_dst_plain" >/dev/null 2>&1 || return 1
    printf '1\n'
  else
    cp "$_src" "$_dst_plain" 2>/dev/null || return 1
    printf '0\n'
  fi
}

# Extract SSAID value for <pkg> from decoded settings_ssaid.xml (handles multi-line & single-line XML).
vdkv_extract_ssaid_from_plain() {
  _plain_xml="$1"
  _pkg="$2"
  [ -f "$_plain_xml" ] || return 1
  awk -v pkg="$_pkg" '
    { doc = doc $0 "\n" }
    END {
      end_pos = index(doc, "</settings>")
      body = (end_pos > 0) ? substr(doc, 1, end_pos - 1) : doc
      rem = body
      while (match(rem, /<setting[ \t\r\n][^>]*>/)) {
        tag = substr(rem, RSTART, RLENGTH)
        rem = substr(rem, RSTART + RLENGTH)
        matched_pkg = ""
        if (match(tag, /[ \t\r\n]package="[^"]*"/)) {
          matched_pkg = substr(tag, RSTART, RLENGTH)
          sub(/^[ \t\r\n]*package="/, "", matched_pkg)
          sub(/"$/, "", matched_pkg)
        } else if (match(tag, /[ \t\r\n]package='\''[^'\'']*'\''/)) {
          matched_pkg = substr(tag, RSTART, RLENGTH)
          sub(/^[ \t\r\n]*package='\''/, "", matched_pkg)
          sub(/'\''$/, "", matched_pkg)
        }
        if (matched_pkg == pkg) {
          val = ""
          if (match(tag, /[ \t\r\n]value="[^"]*"/)) {
            val = substr(tag, RSTART, RLENGTH)
            sub(/^[ \t\r\n]*value="/, "", val)
            sub(/"$/, "", val)
          } else if (match(tag, /[ \t\r\n]value='\''[^'\'']*'\''/)) {
            val = substr(tag, RSTART, RLENGTH)
            sub(/^[ \t\r\n]*value='\''/, "", val)
            sub(/'\''$/, "", val)
          }
          if (val != "") {
            print val
            exit 0
          }
        }
      }
      exit 1
    }
  ' "$_plain_xml"
}

vdkv_read_ssaid_for_pkg() {
  _pkg="$1"
  [ -f "$VDKV_SSAID_FILE" ] || return 1
  _td=$(vdkv_mktemp_dir "vdkv_ssaid") || return 1
  _plain="$_td/ssaid.xml"
  _val=""
  if vdkv_decode_ssaid_to_plain "$VDKV_SSAID_FILE" "$_plain" >/dev/null 2>&1; then
    _val=$(vdkv_extract_ssaid_from_plain "$_plain" "$_pkg" 2>/dev/null || true)
  fi
  rm -rf "$_td"
  [ -n "$_val" ] || return 1
  printf '%s\n' "$_val"
}

# --- Safety Guard: Protected GMS / Play Services packages ---
omk_is_protected_pkg() {
  case "$1" in
    com.google.android.gms|com.google.android.gsf|com.android.vending)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# --- OhMyKeymint injector.toml TOML Reader & Writer ---
# Reads root-level `scoop = [...]` (single-line or multi-line, double or single quotes).
omk_read_scoop_lines() {
  _toml="${1:-$VDKV_OMK_DIR/injector.toml}"
  [ -f "$_toml" ] || return 0
  awk '
    BEGIN { in_root = 1; in_scoop = 0; buf = "" }
    {
      line = $0
      sub(/\r$/, "", line)
      if (!in_scoop) {
        if (line ~ /^[ \t]*\[/) {
          in_root = 0
          next
        }
        if (in_root && line ~ /^[ \t]*scoop[ \t]*=[ \t]*\[/) {
          in_scoop = 1
          sub(/^[ \t]*scoop[ \t]*=[ \t]*\[/, "", line)
        } else {
          next
        }
      }
      # Strip # comments outside quotes
      clean = ""
      in_q = ""
      n = length(line)
      for (i = 1; i <= n; i++) {
        c = substr(line, i, 1)
        if (in_q == "") {
          if (c == "#") break
          if (c == "\"" || c == "\047") in_q = c
          if (c == "]") {
            in_scoop = 0
            break
          }
          clean = clean c
        } else {
          if (c == in_q) in_q = ""
          clean = clean c
        }
      }
      buf = buf " " clean
      if (!in_scoop) {
        # Parse quoted strings out of buf
        rem = buf
        while (match(rem, /"[^"]+"|\047[^\047]+\047/)) {
          tok = substr(rem, RSTART + 1, RLENGTH - 2)
          rem = substr(rem, RSTART + RLENGTH)
          if (tok != "" && !(tok in seen)) {
            seen[tok] = 1
            print tok
          }
        }
        exit 0
      }
    }
  ' "$_toml"
}

# Build valid TOML array line: `scoop = ["a", "b"]` or `scoop = []`
omk_format_scoop_toml_line() {
  awk '
    BEGIN { out = "scoop = ["; first = 1 }
    NF > 0 {
      s = $0
      gsub(/\\/, "\\\\", s)
      gsub(/"/, "\\\"", s)
      if (!first) out = out ", "
      out = out "\"" s "\""
      first = 0
    }
    END { print out "]" }
  '
}

# Atomically write updated scoop array into injector.toml while preserving all sections.
omk_write_scoop_file() {
  _toml="$1"
  _pkgs_text="$2"
  _dir=$(dirname "$_toml")
  mkdir -p "$_dir" || return 1
  vdkv_apply_perms "1017:1017" "0770" "u:object_r:keystore_data_file:s0" "$_dir"

  _scoop_line=$(printf '%s\n' "$_pkgs_text" | omk_format_scoop_toml_line)
  _tmp="${_toml}.vdkv_tmp.$$"

  if [ -f "$_toml" ]; then
    # Timestamped backup (keep last 5 backups)
    _ts=$(date +%Y%m%d_%H%M%S 2>/dev/null || printf 'bak')
    cp -p "$_toml" "${_toml}.bak.${_ts}" 2>/dev/null || true
    _bak_cnt=0
    for _bf in $(ls -1t "${_toml}.bak."* 2>/dev/null); do
      _bak_cnt=$((_bak_cnt + 1))
      if [ "$_bak_cnt" -gt 5 ]; then
        rm -f "$_bf" 2>/dev/null || true
      fi
    done

    awk -v new_line="$_scoop_line" '
      BEGIN {
        in_root = 1
        in_scoop = 0
        replaced = 0
        saw_version = 0
        nlines = 0
      }
      {
        line = $0
        sub(/\r$/, "", line)
        if (in_scoop) {
          # Skip lines until closing bracket outside quotes
          in_q = ""
          closed = 0
          len = length(line)
          for (i = 1; i <= len; i++) {
            c = substr(line, i, 1)
            if (in_q == "") {
              if (c == "#") break
              if (c == "\"" || c == "\047") in_q = c
              if (c == "]") { closed = 1; break }
            } else if (c == in_q) {
              in_q = ""
            }
          }
          if (closed) in_scoop = 0
          next
        }
        if (in_root && line ~ /^[ \t]*\[/) {
          if (!replaced) {
            if (!saw_version) {
              out[++nlines] = "version = 1"
              saw_version = 1
            }
            out[++nlines] = new_line
            out[++nlines] = ""
            replaced = 1
          }
          in_root = 0
          out[++nlines] = line
          next
        }
        if (in_root && line ~ /^[ \t]*version[ \t]*=/) {
          saw_version = 1
          out[++nlines] = line
          next
        }
        if (in_root && line ~ /^[ \t]*scoop[ \t]*=[ \t]*\[/) {
          out[++nlines] = new_line
          replaced = 1
          # Check if closing bracket is on the same line
          rest = line
          sub(/^[ \t]*scoop[ \t]*=[ \t]*\[/, "", rest)
          in_q = ""
          closed = 0
          len = length(rest)
          for (i = 1; i <= len; i++) {
            c = substr(rest, i, 1)
            if (in_q == "") {
              if (c == "#") break
              if (c == "\"" || c == "\047") in_q = c
              if (c == "]") { closed = 1; break }
            } else if (c == in_q) {
              in_q = ""
            }
          }
          if (!closed) in_scoop = 1
          next
        }
        out[++nlines] = line
      }
      END {
        if (!replaced) {
          if (!saw_version) print "version = 1"
          for (i = 1; i <= nlines; i++) print out[i]
          print new_line
        } else {
          if (!saw_version) print "version = 1"
          for (i = 1; i <= nlines; i++) print out[i]
        }
      }
    ' "$_toml" > "$_tmp" || { rm -f "$_tmp"; return 1; }
  else
    cat > "$_tmp" <<EOF
# VD-KeyVault managed OhMyKeymint injector config (EvoX PIF/TrickyStore safe)
version = 1
$_scoop_line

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
update_subcomponent = true
list_entries = true
delete_key = true
grant = true
ungrant = true
get_number_of_entries = true
list_entries_batched = true
get_supplementary_attestation_info = true
EOF
  fi

  mv -f "$_tmp" "$_toml" || { rm -f "$_tmp"; return 1; }
  vdkv_apply_perms "1017:1017" "0600" "u:object_r:keystore_data_file:s0" "$_toml"
  return 0
}

# --- Vector (LSPosed) CLI Auto-Sync Helpers ---
omk_vector_list_scope() {
  [ -x "$VDKV_VECTOR_CLI" ] || return 0
  vdkv_run_android "$VDKV_VECTOR_CLI" scope ls "$VDKV_VECTOR_MOD_PKG" 2>/dev/null | awk '
    $1 == "APP_PACKAGE" || $1 ~ /^-+$/ || $1 == "" { next }
    {
      pkg = $1
      sub(/\/[0-9]+$/, "", pkg)
      if (pkg ~ /^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+$/ && !(pkg in seen)) {
        seen[pkg] = 1
        print pkg
      }
    }
  '
}

omk_vector_is_enabled() {
  [ -x "$VDKV_VECTOR_CLI" ] || return 1
  vdkv_run_android "$VDKV_VECTOR_CLI" modules ls 2>/dev/null | awk -v p="$VDKV_VECTOR_MOD_PKG" '
    $1 == p && tolower($3) == "enabled" { found = 1; exit }
    END { exit found ? 0 : 1 }
  '
}

# Enable com.akram.portablekeystore and append <pkg>/0 to scope WITHOUT overwriting existing scope!
omk_vector_sync_add() {
  _pkg="$1"
  vdkv_validate_pkg "$_pkg" || return 1
  [ -x "$VDKV_VECTOR_CLI" ] || return 1
  vdkv_run_android "$VDKV_VECTOR_CLI" modules enable "$VDKV_VECTOR_MOD_PKG" >/dev/null 2>&1 || true
  vdkv_run_android "$VDKV_VECTOR_CLI" scope add "$VDKV_VECTOR_MOD_PKG" "${_pkg}/0" >/dev/null 2>&1
}

# Remove <pkg>/0 from com.akram.portablekeystore scope WITHOUT disturbing other scoped apps!
omk_vector_sync_remove() {
  _pkg="$1"
  vdkv_validate_pkg "$_pkg" || return 1
  [ -x "$VDKV_VECTOR_CLI" ] || return 1
  vdkv_run_android "$VDKV_VECTOR_CLI" scope rm "$VDKV_VECTOR_MOD_PKG" "${_pkg}/0" >/dev/null 2>&1
}

omk_vector_has_pkg() {
  _pkg="$1"
  [ -x "$VDKV_VECTOR_CLI" ] || return 1
  for _vp in $(omk_vector_list_scope); do
    if [ "$_vp" = "$_pkg" ]; then
      return 0
    fi
  done
  return 1
}

omk_vector_list() {
  _vec_cli="false"
  _vec_inst="false"
  _vec_en="false"
  _vec_scope_lines=""
  if vdkv_get_pkg_uid "$VDKV_VECTOR_MOD_PKG" >/dev/null 2>&1; then
    _vec_inst="true"
  fi
  if [ -x "$VDKV_VECTOR_CLI" ]; then
    _vec_cli="true"
    omk_vector_is_enabled && _vec_en="true"
    _vec_scope_lines=$(omk_vector_list_scope)
  fi

  _scoop_lines=$(omk_read_scoop_lines "$VDKV_OMK_DIR/injector.toml")
  _orphan_lines=""
  _vg_viol_lines=""
  _vg_safe="true"
  _vec_cnt=0
  if [ -n "$_vec_scope_lines" ]; then
    for _vp in $_vec_scope_lines; do
      [ -n "$_vp" ] || continue
      _vec_cnt=$((_vec_cnt + 1))
      if omk_is_protected_pkg "$_vp"; then
        _vg_safe="false"
        _vg_viol_lines="${_vg_viol_lines}${_vg_viol_lines:+
}${_vp}"
      fi
      _in_s=0
      for _sp in $_scoop_lines; do
        if [ "$_sp" = "$_vp" ]; then
          _in_s=1
          break
        fi
      done
      if [ "$_in_s" -eq 0 ]; then
        _orphan_lines="${_orphan_lines}${_orphan_lines:+
}${_vp}"
      fi
    done
  fi

  _vec_json=$(printf '%s\n' "$_vec_scope_lines" | vdkv_json_string_array_from_lines)
  _orphan_json=$(printf '%s\n' "$_orphan_lines" | vdkv_json_string_array_from_lines)
  _vg_viol_json=$(printf '%s\n' "$_vg_viol_lines" | vdkv_json_string_array_from_lines)
  printf '{"ok":true,"vector_cli_available":%s,"vector_module_installed":%s,"vector_module_enabled":%s,"count":%s,"vector_scope":%s,"orphan_vector_scope":%s,"vector_gms_safe":%s,"vector_gms_violations":%s}\n' \
    "$_vec_cli" "$_vec_inst" "$_vec_en" "$_vec_cnt" "$_vec_json" "$_orphan_json" "$_vg_safe" "$_vg_viol_json"
  return 0
}

omk_vector_add() {
  _pkg=""
  _force_unsafe=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --force-unsafe) _force_unsafe=1 ;;
      -*)
        printf '{"ok":false,"error":"unknown_flag","flag":"%s"}\n' "$(vdkv_json_escape "$1")"
        return 1
        ;;
      *)
        if [ -z "$_pkg" ]; then
          _pkg="$1"
        else
          printf '{"ok":false,"error":"unexpected_argument","arg":"%s"}\n' "$(vdkv_json_escape "$1")"
          return 1
        fi
        ;;
    esac
    shift
  done

  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s","message_en":"Invalid Android package name.","message_ar":"اسم حزمة أندرويد غير صالح."}\n' \
      "$(vdkv_json_escape "$_pkg")"
    return 1
  fi

  if omk_is_protected_pkg "$_pkg" && [ "$_force_unsafe" -ne 1 ]; then
    printf '{"ok":false,"blocked":true,"package":"%s","error":"protected_gms_package","message_en":"Blocked: %s is protected to preserve ROM built-in PIF / TrickyStore (e.g., Evolution X). Pass --force-unsafe to override.","message_ar":"محظور للحماية: الحزمة %s محمية للحفاظ على PIF و TrickyStore المدمجين في الروم (مثل Evolution X). مرّر --force-unsafe للتجاوز."}\n' \
      "$_pkg" "$_pkg" "$_pkg"
    return 2
  fi

  if [ ! -x "$VDKV_VECTOR_CLI" ]; then
    printf '{"ok":false,"error":"vector_cli_unavailable","package":"%s","message_en":"Vector / LSPosed CLI not found at %s.","message_ar":"أداة Vector / LSPosed CLI غير موجودة في المسار %s."}\n' \
      "$_pkg" "$(vdkv_json_escape "$VDKV_VECTOR_CLI")" "$(vdkv_json_escape "$VDKV_VECTOR_CLI")"
    return 1
  fi

  if ! omk_vector_sync_add "$_pkg"; then
    printf '{"ok":false,"error":"vector_add_failed","package":"%s","message_en":"Failed to add %s to Vector Portable Keystore scope.","message_ar":"تعذّرت إضافة %s إلى سكوب Vector Portable Keystore."}\n' \
      "$_pkg" "$_pkg" "$_pkg"
    return 1
  fi

  _vec_en="false"
  omk_vector_is_enabled && _vec_en="true"
  _vec_lines=$(omk_vector_list_scope)
  _in_vec="false"
  for _vp in $_vec_lines; do
    [ "$_vp" = "$_pkg" ] && { _in_vec="true"; break; }
  done
  _vec_json=$(printf '%s\n' "$_vec_lines" | vdkv_json_string_array_from_lines)
  printf '{"ok":true,"action":"vector_add","package":"%s","in_vector_scope":%s,"vector_module_enabled":%s,"vector_scope":%s}\n' \
    "$_pkg" "$_in_vec" "$_vec_en" "$_vec_json"
  return 0
}

omk_vector_remove() {
  _pkg=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -*)
        printf '{"ok":false,"error":"unknown_flag","flag":"%s"}\n' "$(vdkv_json_escape "$1")"
        return 1
        ;;
      *)
        if [ -z "$_pkg" ]; then
          _pkg="$1"
        else
          printf '{"ok":false,"error":"unexpected_argument","arg":"%s"}\n' "$(vdkv_json_escape "$1")"
          return 1
        fi
        ;;
    esac
    shift
  done

  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s","message_en":"Invalid Android package name.","message_ar":"اسم حزمة أندرويد غير صالح."}\n' \
      "$(vdkv_json_escape "$_pkg")"
    return 1
  fi

  if [ ! -x "$VDKV_VECTOR_CLI" ]; then
    printf '{"ok":false,"error":"vector_cli_unavailable","package":"%s","message_en":"Vector / LSPosed CLI not found at %s.","message_ar":"أداة Vector / LSPosed CLI غير موجودة في المسار %s."}\n' \
      "$_pkg" "$(vdkv_json_escape "$VDKV_VECTOR_CLI")" "$(vdkv_json_escape "$VDKV_VECTOR_CLI")"
    return 1
  fi

  if ! omk_vector_sync_remove "$_pkg"; then
    printf '{"ok":false,"error":"vector_remove_failed","package":"%s","message_en":"Failed to remove %s from Vector Portable Keystore scope.","message_ar":"تعذّرت إزالة %s من سكوب Vector Portable Keystore."}\n' \
      "$_pkg" "$_pkg" "$_pkg"
    return 1
  fi

  _vec_lines=$(omk_vector_list_scope)
  _in_vec="false"
  for _vp in $_vec_lines; do
    [ "$_vp" = "$_pkg" ] && { _in_vec="true"; break; }
  done
  _vec_json=$(printf '%s\n' "$_vec_lines" | vdkv_json_string_array_from_lines)
  printf '{"ok":true,"action":"vector_remove","package":"%s","in_vector_scope":%s,"vector_scope":%s}\n' \
    "$_pkg" "$_in_vec" "$_vec_json"
  return 0
}

# --- Public Commands / Functions ---

omk_reload() {
  _target="${1:-injector}"
  case "$_target" in
    injector|keymint|all) ;;
    *)
      printf '{"ok":false,"error":"invalid_reload_target","message":"Target must be injector, keymint, or all"}\n'
      return 1
      ;;
  esac
  mkdir -p "$VDKV_OMK_STATE_DIR" 2>/dev/null || true
  _trig="$VDKV_OMK_STATE_DIR/restart.${_target}"
  : > "$_trig" 2>/dev/null || touch "$_trig" 2>/dev/null || {
    printf '{"ok":false,"error":"trigger_failed","trigger_file":"%s"}\n' "$(vdkv_json_escape "$_trig")"
    return 1
  }
  printf '{"ok":true,"target":"%s","trigger_file":"%s"}\n' "$_target" "$(vdkv_json_escape "$_trig")"
  return 0
}

omk_list() {
  _toml="$VDKV_OMK_DIR/injector.toml"
  _exists="false"
  [ -f "$_toml" ] && _exists="true"
  _scoop_lines=$(omk_read_scoop_lines "$_toml")
  _cnt=0
  _prot_lines=""
  if [ -n "$_scoop_lines" ]; then
    _cnt=$(printf '%s\n' "$_scoop_lines" | awk 'NF>0 {c++} END{print c+0}')
    for _p in $_scoop_lines; do
      if omk_is_protected_pkg "$_p"; then
        _prot_lines="${_prot_lines}${_prot_lines:+
}${_p}"
      fi
    done
  fi
  _scoop_json=$(printf '%s\n' "$_scoop_lines" | vdkv_json_string_array_from_lines)
  _prot_json=$(printf '%s\n' "$_prot_lines" | vdkv_json_string_array_from_lines)
  printf '{"ok":true,"injector_exists":%s,"count":%s,"scoop":%s,"protected_in_scoop":%s}\n' \
    "$_exists" "$_cnt" "$_scoop_json" "$_prot_json"
}

omk_pid_alive() {
  _pidfile="$1"
  [ -r "$_pidfile" ] || return 1
  _pid=$(cat "$_pidfile" 2>/dev/null | tr -dc '0-9')
  [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null
}

# Check keystore2 injection WITHOUT calling the pidof binary (avoids D-state hang on Android 15-17).
# Matches either the payload ident OR any OhMyKeymint injector binary path in /proc/<pid>/maps.
omk_is_keystore2_injected() {
  _payload="$VDKV_OMK_STATE_DIR/injector.payload"
  [ -r "$_payload" ] || return 1
  _kspid=$(awk '$1 ~ /^[0-9]+$/ { print $1; exit }' "$_payload" 2>/dev/null)
  _ident=$(awk '$1 ~ /^[0-9]+$/ && $2 != "" { print $2; exit }' "$_payload" 2>/dev/null)
  [ -n "$_kspid" ] || return 1
  if [ "$VDKV_PROC_DIR" = "/proc" ]; then
    kill -0 "$_kspid" 2>/dev/null || return 1
  fi
  _maps="$VDKV_PROC_DIR/$_kspid/maps"
  [ -r "$_maps" ] || return 1
  awk \
    -v ident="$_ident" \
    -v p1="$VDKV_OMK_MOD_DIR/libs/arm64-v8a/inject" \
    -v p2="$VDKV_OMK_MOD_DIR/inject" \
    -v p3="$VDKV_OMK_STATE_DIR/inject" \
    -v p4="/data/adb/modules/oh_my_keymint/libs/arm64-v8a/inject" \
    -v p5="/data/adb/modules/ohmykeymint/libs/arm64-v8a/inject" '
    (ident != "" && index($0, ident) > 0) ||
    (p1 != "" && index($0, p1) > 0) ||
    (p2 != "" && index($0, p2) > 0) ||
    (p3 != "" && index($0, p3) > 0) ||
    index($0, p4) > 0 ||
    index($0, p5) > 0 {
      found = 1
      exit
    }
    END { exit found ? 0 : 1 }
  ' "$_maps" 2>/dev/null
}

# Parse /data/misc/keystore/omk/crash_count safely.
# Supports both 2-line format ("<boot_id_uuid>\n<count>") and legacy single-line "<count>".
omk_read_crash_count() {
  _cf="${1:-$VDKV_OMK_DIR/crash_count}"
  [ -r "$_cf" ] || { printf '0\n'; return 0; }
  _cur_boot=""
  if [ -r "$VDKV_BOOT_ID_FILE" ]; then
    _cur_boot=$(awk 'NF > 0 { gsub(/\r/, ""); print tolower($1); exit }' "$VDKV_BOOT_ID_FILE" 2>/dev/null || true)
  fi
  awk -v cur_boot="$_cur_boot" '
    BEGIN {
      file_boot = ""
      count = 0
      has_count = 0
      non_empty = 0
    }
    {
      s = $0
      gsub(/\r/, "", s)
      gsub(/^[ \t]+|[ \t]+$/, "", s)
      if (s == "") next
      non_empty++
      if (non_empty == 1 && tolower(s) ~ /^[0-9a-f]+-[0-9a-f]+-[0-9a-f]+-[0-9a-f]+-[0-9a-f]+$/) {
        file_boot = tolower(s)
        next
      }
      if (s ~ /^[0-9]+$/) {
        count = s + 0
        has_count = 1
      }
    }
    END {
      if (file_boot != "" && cur_boot != "" && file_boot != cur_boot) {
        printf "0\n"
      } else if (has_count) {
        printf "%.0f\n", count
      } else {
        printf "0\n"
      }
    }
  ' "$_cf" 2>/dev/null || printf '0\n'
}

omk_status() {
  _omk_inst="false"
  if [ -d "$VDKV_OMK_DIR" ] || [ -d "$VDKV_OMK_MOD_DIR" ]; then
    _omk_inst="true"
  fi
  _omk_ver=""
  if [ -r "$VDKV_OMK_MOD_DIR/module.prop" ]; then
    _omk_ver=$(awk -F= '$1=="version"{sub(/^version=/,""); print; exit}' "$VDKV_OMK_MOD_DIR/module.prop" 2>/dev/null | tr -d '\r')
  fi
  _cfg="false"; [ -f "$VDKV_OMK_DIR/config.toml" ] && _cfg="true"
  _inj="false"; [ -f "$VDKV_OMK_DIR/injector.toml" ] && _inj="true"
  _kbx="false"; [ -f "$VDKV_OMK_DIR/keybox.xml" ] && _kbx="true"
  _kdb="false"; [ -f "$VDKV_OMK_KEYMASTER_DB" ] && _kdb="true"
  _kdt="false"; [ -f "$VDKV_OMK_DATA_DIR/keymint.dat" ] && _kdt="true"

  _km_run="false"
  omk_pid_alive "$VDKV_OMK_STATE_DIR/keymint-daemon.pid" && _km_run="true"
  _inj_run="false"
  omk_pid_alive "$VDKV_OMK_STATE_DIR/injector-daemon.pid" && _inj_run="true"
  _ks_inj="false"
  omk_is_keystore2_injected && _ks_inj="true"

  _crash=$(omk_read_crash_count "$VDKV_OMK_DIR/crash_count")
  vdkv_validate_uint "$_crash" || _crash=0

  _scoop_lines=$(omk_read_scoop_lines "$VDKV_OMK_DIR/injector.toml")
  _scoop_cnt=0
  _viol_lines=""
  _shield_safe="true"
  if [ -n "$_scoop_lines" ]; then
    _scoop_cnt=$(printf '%s\n' "$_scoop_lines" | awk 'NF>0 {c++} END{print c+0}')
    for _p in $_scoop_lines; do
      if omk_is_protected_pkg "$_p"; then
        _shield_safe="false"
        _viol_lines="${_viol_lines}${_viol_lines:+
}${_p}"
      fi
    done
  fi
  _scoop_json=$(printf '%s\n' "$_scoop_lines" | vdkv_json_string_array_from_lines)
  _viol_json=$(printf '%s\n' "$_viol_lines" | vdkv_json_string_array_from_lines)

  _vec_cli="false"
  _vec_inst="false"
  _vec_en="false"
  _vec_scope_lines=""
  if vdkv_get_pkg_uid "$VDKV_VECTOR_MOD_PKG" >/dev/null 2>&1; then
    _vec_inst="true"
  fi
  if [ -x "$VDKV_VECTOR_CLI" ]; then
    _vec_cli="true"
    omk_vector_is_enabled && _vec_en="true"
    _vec_scope_lines=$(omk_vector_list_scope)
  fi

  _vec_cnt=0
  _orphan_lines=""
  _vg_viol_lines=""
  _vg_safe="true"
  if [ -n "$_vec_scope_lines" ]; then
    for _vp in $_vec_scope_lines; do
      [ -n "$_vp" ] || continue
      _vec_cnt=$((_vec_cnt + 1))
      if omk_is_protected_pkg "$_vp"; then
        _vg_safe="false"
        _vg_viol_lines="${_vg_viol_lines}${_vg_viol_lines:+
}${_vp}"
      fi
      _found_s=0
      for _sp in $_scoop_lines; do
        if [ "$_sp" = "$_vp" ]; then
          _found_s=1
          break
        fi
      done
      if [ "$_found_s" -eq 0 ]; then
        _orphan_lines="${_orphan_lines}${_orphan_lines:+
}${_vp}"
      fi
    done
  fi
  _vec_scope_json=$(printf '%s\n' "$_vec_scope_lines" | vdkv_json_string_array_from_lines)
  _orphan_json=$(printf '%s\n' "$_orphan_lines" | vdkv_json_string_array_from_lines)
  _vg_viol_json=$(printf '%s\n' "$_vg_viol_lines" | vdkv_json_string_array_from_lines)

  _live_cfg_sha=""
  if [ -f "$VDKV_OMK_DIR/config.toml" ]; then
    _live_cfg_sha=$(vdkv_sha256 "$VDKV_OMK_DIR/config.toml" 2>/dev/null || true)
  fi

  _pending="false"
  [ -f "$VDKV_POST_FS_SCRIPT" ] && _pending="true"

  printf '{"ok":true,"omk_installed":%s,"omk_version":"%s","config_exists":%s,"injector_exists":%s,"keybox_exists":%s,"keymaster_db_exists":%s,"keymint_dat_exists":%s,"keymint_daemon_running":%s,"injector_daemon_running":%s,"keystore2_injected":%s,"crash_count":%s,"scoop":%s,"scoop_count":%s,"gms_shield_safe":%s,"gms_shield_violations":%s,"protected_packages":["com.google.android.gms","com.google.android.gsf","com.android.vending"],"vector_cli_available":%s,"vector_module_installed":%s,"vector_module_enabled":%s,"vector_scope":%s,"vector_scope_count":%s,"orphan_vector_scope":%s,"vector_gms_safe":%s,"vector_gms_violations":%s,"live_config_sha256":"%s","pending_reboot":%s}\n' \
    "$_omk_inst" "$(vdkv_json_escape "$_omk_ver")" \
    "$_cfg" "$_inj" "$_kbx" "$_kdb" "$_kdt" \
    "$_km_run" "$_inj_run" "$_ks_inj" "$_crash" \
    "$_scoop_json" "$_scoop_cnt" "$_shield_safe" "$_viol_json" \
    "$_vec_cli" "$_vec_inst" "$_vec_en" "$_vec_scope_json" "$_vec_cnt" \
    "$_orphan_json" "$_vg_safe" "$_vg_viol_json" \
    "$(vdkv_json_escape "$_live_cfg_sha")" "$_pending"
}

omk_add() {
  _pkg=""
  _force_unsafe=0
  _no_reload=0
  _with_vector=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --force-unsafe) _force_unsafe=1 ;;
      --no-reload)    _no_reload=1 ;;
      --with-vector)  _with_vector=1 ;;
      --no-vector)    _with_vector=0 ;;
      -*)
        printf '{"ok":false,"error":"unknown_flag","flag":"%s"}\n' "$(vdkv_json_escape "$1")"
        return 1
        ;;
      *)
        if [ -z "$_pkg" ]; then
          _pkg="$1"
        else
          printf '{"ok":false,"error":"unexpected_argument","arg":"%s"}\n' "$(vdkv_json_escape "$1")"
          return 1
        fi
        ;;
    esac
    shift
  done

  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s","message_en":"Invalid Android package name.","message_ar":"اسم حزمة أندرويد غير صالح."}\n' \
      "$(vdkv_json_escape "$_pkg")"
    return 1
  fi

  if omk_is_protected_pkg "$_pkg" && [ "$_force_unsafe" -ne 1 ]; then
    printf '{"ok":false,"blocked":true,"package":"%s","error":"protected_gms_package","message_en":"Blocked: %s is protected to preserve ROM built-in PIF / TrickyStore (e.g., Evolution X). Pass --force-unsafe to override.","message_ar":"محظور للحماية: الحزمة %s محمية للحفاظ على PIF و TrickyStore المدمجين في الروم (مثل Evolution X). مرّر --force-unsafe للتجاوز."}\n' \
      "$_pkg" "$_pkg" "$_pkg"
    return 2
  fi

  _toml="$VDKV_OMK_DIR/injector.toml"
  _cur=$(omk_read_scoop_lines "$_toml")
  _already="false"
  for _p in $_cur; do
    if [ "$_p" = "$_pkg" ]; then
      _already="true"
      break
    fi
  done

  if [ "$_already" = "false" ]; then
    _new="${_cur}${_cur:+
}${_pkg}"
    omk_write_scoop_file "$_toml" "$_new" || {
      printf '{"ok":false,"error":"write_injector_failed","package":"%s"}\n' "$_pkg"
      return 1
    }
  else
    _new="$_cur"
    # Ensure file exists even if empty edge case
    [ -f "$_toml" ] || omk_write_scoop_file "$_toml" "$_new" || return 1
  fi

  # v1.0.1: Vector (StrongBox Strip) is decoupled by default — only sync if --with-vector was requested.
  _vec_synced="false"
  if [ "$_with_vector" -eq 1 ] && [ -x "$VDKV_VECTOR_CLI" ]; then
    if omk_vector_sync_add "$_pkg"; then
      _vec_synced="true"
    fi
  fi

  _in_vec="false"
  if [ -x "$VDKV_VECTOR_CLI" ] && omk_vector_has_pkg "$_pkg"; then
    _in_vec="true"
  fi

  _reloaded="false"
  if [ "$_no_reload" -ne 1 ]; then
    mkdir -p "$VDKV_OMK_STATE_DIR" 2>/dev/null || true
    if : > "$VDKV_OMK_STATE_DIR/restart.injector" 2>/dev/null; then
      _reloaded="true"
    fi
  fi

  _final_scoop=$(omk_read_scoop_lines "$_toml")
  _scoop_json=$(printf '%s\n' "$_final_scoop" | vdkv_json_string_array_from_lines)
  printf '{"ok":true,"action":"add","package":"%s","already_present":%s,"scoop":%s,"vector_synced":%s,"in_vector_scope":%s,"reloaded":%s}\n' \
    "$_pkg" "$_already" "$_scoop_json" "$_vec_synced" "$_in_vec" "$_reloaded"
  return 0
}

omk_remove() {
  _pkg=""
  _no_reload=0
  _with_vector=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --no-reload)   _no_reload=1 ;;
      --with-vector) _with_vector=1 ;;
      --no-vector)   _with_vector=0 ;;
      -*)
        printf '{"ok":false,"error":"unknown_flag","flag":"%s"}\n' "$(vdkv_json_escape "$1")"
        return 1
        ;;
      *)
        if [ -z "$_pkg" ]; then
          _pkg="$1"
        else
          printf '{"ok":false,"error":"unexpected_argument","arg":"%s"}\n' "$(vdkv_json_escape "$1")"
          return 1
        fi
        ;;
    esac
    shift
  done

  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s","message_en":"Invalid Android package name.","message_ar":"اسم حزمة أندرويد غير صالح."}\n' \
      "$(vdkv_json_escape "$_pkg")"
    return 1
  fi

  _toml="$VDKV_OMK_DIR/injector.toml"
  _cur=$(omk_read_scoop_lines "$_toml")
  _was_present="false"
  _new=""
  for _p in $_cur; do
    if [ "$_p" = "$_pkg" ]; then
      _was_present="true"
    else
      _new="${_new}${_new:+
}${_p}"
    fi
  done

  if [ "$_was_present" = "true" ] && [ -f "$_toml" ]; then
    omk_write_scoop_file "$_toml" "$_new" || {
      printf '{"ok":false,"error":"write_injector_failed","package":"%s"}\n' "$_pkg"
      return 1
    }
  fi

  # v1.0.1: Decoupled from Vector by default — only remove Vector scope if --with-vector was requested.
  _vec_synced="false"
  if [ "$_with_vector" -eq 1 ] && [ -x "$VDKV_VECTOR_CLI" ]; then
    if omk_vector_sync_remove "$_pkg"; then
      _vec_synced="true"
    fi
  fi

  _in_vec="false"
  if [ -x "$VDKV_VECTOR_CLI" ] && omk_vector_has_pkg "$_pkg"; then
    _in_vec="true"
  fi

  _reloaded="false"
  if [ "$_no_reload" -ne 1 ] && [ "$_was_present" = "true" ]; then
    mkdir -p "$VDKV_OMK_STATE_DIR" 2>/dev/null || true
    if : > "$VDKV_OMK_STATE_DIR/restart.injector" 2>/dev/null; then
      _reloaded="true"
    fi
  fi

  _final_scoop=$(omk_read_scoop_lines "$_toml")
  _scoop_json=$(printf '%s\n' "$_final_scoop" | vdkv_json_string_array_from_lines)
  printf '{"ok":true,"action":"remove","package":"%s","was_present":%s,"scoop":%s,"vector_synced":%s,"in_vector_scope":%s,"reloaded":%s}\n' \
    "$_pkg" "$_was_present" "$_scoop_json" "$_vec_synced" "$_in_vec" "$_reloaded"
  return 0
}

# Inspect a single app's portability readiness across OMK, HW TEE, AccountManager, SSAID & Vector.
omk_inspect() {
  _pkg="$1"
  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s","message_en":"Invalid Android package name.","message_ar":"اسم حزمة أندرويد غير صالح."}\n' \
      "$(vdkv_json_escape "$_pkg")"
    return 1
  fi

  _uid=""
  _installed="false"
  if _uid=$(vdkv_get_pkg_uid "$_pkg" 2>/dev/null); then
    _installed="true"
  fi

  _in_omk="false"
  for _p in $(omk_read_scoop_lines "$VDKV_OMK_DIR/injector.toml"); do
    if [ "$_p" = "$_pkg" ]; then
      _in_omk="true"
      break
    fi
  done

  _prot="false"
  omk_is_protected_pkg "$_pkg" && _prot="true"

  _vec_avail="false"
  _in_vec="false"
  if [ -x "$VDKV_VECTOR_CLI" ]; then
    _vec_avail="true"
    for _vp in $(omk_vector_list_scope); do
      if [ "$_vp" = "$_pkg" ]; then
        _in_vec="true"
        break
      fi
    done
  fi

  _td=$(vdkv_mktemp_dir "vdkv_insp") || {
    printf '{"ok":false,"error":"temp_dir_failed"}\n'
    return 1
  }

  _ssaid=""
  if [ -f "$VDKV_SSAID_FILE" ]; then
    if vdkv_decode_ssaid_to_plain "$VDKV_SSAID_FILE" "$_td/ssaid.xml" >/dev/null 2>&1; then
      _ssaid=$(vdkv_extract_ssaid_from_plain "$_td/ssaid.xml" "$_pkg" 2>/dev/null || true)
    fi
  fi

  _omk_key_cnt=0
  _omk_super_cnt=0
  _omk_keys_json="[]"
  _hw_key_cnt=0
  _hw_sb_cnt=0
  _hw_shadow_cnt=0
  _hw_active_cnt=0
  _hw_keys_json="[]"
  : > "$_td/omk_aliases.txt"

  if [ "$_installed" = "true" ] && vdkv_validate_uint "$_uid"; then
    # 1. Inspect OMK keymaster.db (read-only snapshot)
    if [ -f "$VDKV_OMK_KEYMASTER_DB" ] && vdkv_sqlite_snapshot "$VDKV_OMK_KEYMASTER_DB" "$_td/omk.db"; then
      _has_ke=$(vdkv_sqlite3 "$_td/omk.db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='keyentry';" 2>/dev/null)
      if [ "$_has_ke" = "1" ]; then
        _has_be=$(vdkv_sqlite3 "$_td/omk.db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='blobentry';" 2>/dev/null)
        _has_bm=$(vdkv_sqlite3 "$_td/omk.db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='blobmetadata';" 2>/dev/null)
        _has_kp=$(vdkv_sqlite3 "$_td/omk.db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='keyparameter';" 2>/dev/null)

        _be_expr="0"
        [ "$_has_be" = "1" ] && _be_expr="(SELECT COUNT(*) FROM blobentry b WHERE b.keyentryid = k.id)"

        _sup_expr="0"
        if [ "$_has_be" = "1" ] && [ "$_has_bm" = "1" ]; then
          _sup_expr="(SELECT CASE WHEN EXISTS(SELECT 1 FROM blobentry b JOIN blobmetadata m ON m.blobentryid = b.id WHERE b.keyentryid = k.id AND ((m.tag = 0 AND m.data IS NOT NULL AND CAST(m.data AS INTEGER) != 0) OR m.tag IN (1, 2, 3))) THEN 1 ELSE 0 END)"
        fi

        _algo_expr="-1"
        _size_expr="0"
        if [ "$_has_kp" = "1" ]; then
          # AOSP KeyMint Tag::ALGORITHM = 268435458 (0x10000002), Tag::KEY_SIZE = 805306371 (0x30000003)
          _algo_expr="COALESCE((SELECT CAST(p.data AS INTEGER) FROM keyparameter p WHERE p.keyentryid = k.id AND p.tag = 268435458 LIMIT 1), -1)"
          _size_expr="COALESCE((SELECT CAST(p.data AS INTEGER) FROM keyparameter p WHERE p.keyentryid = k.id AND p.tag = 805306371 LIMIT 1), 0)"
        fi

        _rows=$(vdkv_sqlite3 -separator "$VDKV_US" "$_td/omk.db" "
          SELECT k.id,
                 replace(replace(COALESCE(CAST(k.alias AS TEXT), ''), char(10), ' '), char(13), ''),
                 COALESCE(k.state, 0),
                 ${_be_expr},
                 ${_sup_expr},
                 ${_algo_expr},
                 ${_size_expr}
          FROM keyentry k
          WHERE k.domain = 0 AND k.namespace = ${_uid}
          ORDER BY k.id;
        " 2>/dev/null || true)

        if [ -n "$_rows" ]; then
          _omk_key_cnt=$(printf '%s\n' "$_rows" | awk 'NF>0{c++} END{print c+0}')
          _omk_super_cnt=$(printf '%s\n' "$_rows" | awk -F "$VDKV_US" '$5 == 1 {c++} END{print c+0}')
          printf '%s\n' "$_rows" | awk -F "$VDKV_US" 'NF >= 2 && $2 != "" { print $2 }' > "$_td/omk_aliases.txt"
          _omk_keys_json=$(printf '%s\n' "$_rows" | awk -F "$VDKV_US" '
            function algo_name(id) {
              if (id == 1) return "RSA"
              if (id == 3) return "EC"
              if (id == 32) return "AES"
              if (id == 33) return "3DES"
              if (id == 128) return "HMAC"
              return "UNKNOWN"
            }
            BEGIN { printf "["; first = 1 }
            NF >= 7 {
              alias = $2
              gsub(/\\/, "\\\\", alias)
              gsub(/"/, "\\\"", alias)
              gsub(/\t/, "\\t", alias)
              sup = ($5 == 1) ? "true" : "false"
              aid = $6 + 0
              aname = algo_name(aid)
              if (!first) printf ","
              printf "{\"id\":%s,\"alias\":\"%s\",\"state\":%s,\"blob_count\":%s,\"super_encrypted\":%s,\"algorithm_id\":%d,\"algorithm\":\"%s\",\"key_size\":%d}",
                $1, alias, $3 + 0, $4 + 0, sup, aid, aname, $7 + 0
              first = 0
            }
            END { printf "]" }
          ')
        fi
      fi
    fi

    # 2. Inspect Hardware TEE / StrongBox /data/misc/keystore/persistent.sqlite
    if [ -f "$VDKV_SYS_KEYSTORE_DB" ] && vdkv_sqlite_snapshot "$VDKV_SYS_KEYSTORE_DB" "$_td/sys.db"; then
      _has_ske=$(vdkv_sqlite3 "$_td/sys.db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='keyentry';" 2>/dev/null)
      if [ "$_has_ske" = "1" ]; then
        _has_skp=$(vdkv_sqlite3 "$_td/sys.db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='keyparameter';" 2>/dev/null)
        _has_skp_sl=""
        if [ "$_has_skp" = "1" ]; then
          _has_skp_sl=$(vdkv_sqlite3 "$_td/sys.db" "PRAGMA table_info(keyparameter);" 2>/dev/null | awk -F'|' '$2 == "security_level" { print 1; exit }')
        fi
        _salgo_expr="-1"
        _ssize_expr="0"
        _ssb_expr="0"
        _ssl_expr="1"
        if [ "$_has_skp" = "1" ]; then
          _salgo_expr="COALESCE((SELECT CAST(p.data AS INTEGER) FROM keyparameter p WHERE p.keyentryid = k.id AND p.tag = 268435458 LIMIT 1), -1)"
          _ssize_expr="COALESCE((SELECT CAST(p.data AS INTEGER) FROM keyparameter p WHERE p.keyentryid = k.id AND p.tag = 805306371 LIMIT 1), 0)"
          if [ "$_has_skp_sl" = "1" ]; then
            # AOSP SecurityLevel: 0=SOFTWARE, 1=TRUSTED_ENVIRONMENT, 2=STRONGBOX (100=KEYSTORE-enforced tags)
            _ssb_expr="CASE WHEN EXISTS(SELECT 1 FROM keyparameter p WHERE p.keyentryid = k.id AND p.security_level = 2) THEN 1 ELSE 0 END"
            _ssl_expr="COALESCE((SELECT MAX(p.security_level) FROM keyparameter p WHERE p.keyentryid = k.id AND p.security_level IN (0, 1, 2)), 1)"
          fi
        fi

        _hw_rows=$(vdkv_sqlite3 -separator "$VDKV_US" "$_td/sys.db" "
          SELECT k.id,
                 replace(replace(COALESCE(CAST(k.alias AS TEXT), ''), char(10), ' '), char(13), ''),
                 COALESCE(k.state, 0),
                 ${_ssb_expr},
                 ${_ssl_expr},
                 ${_salgo_expr},
                 ${_ssize_expr}
          FROM keyentry k
          WHERE k.domain = 0 AND k.namespace = ${_uid}
          ORDER BY k.id;
        " 2>/dev/null || true)

        if [ -n "$_hw_rows" ]; then
          printf '%s\n' "$_hw_rows" > "$_td/hw_rows.txt"
          _hw_summary=$(awk -F "$VDKV_US" -v in_omk="$_in_omk" -v af="$_td/omk_aliases.txt" '
            BEGIN {
              while ((getline al < af) > 0) {
                if (al != "") omk_al[al] = 1
              }
              close(af)
              tot = 0; sb = 0; sh = 0; act = 0
            }
            NF >= 7 {
              tot++
              is_sb = ($4 + 0 == 1) ? 1 : 0
              if (is_sb) sb++
              is_sh = (in_omk == "true" && !is_sb && $2 != "" && ($2 in omk_al)) ? 1 : 0
              if (is_sh) sh++
              else act++
            }
            END { printf "%d %d %d %d\n", tot, sb, sh, act }
          ' "$_td/hw_rows.txt")
          _hw_key_cnt=$(printf '%s' "$_hw_summary" | awk '{print $1+0}')
          _hw_sb_cnt=$(printf '%s' "$_hw_summary" | awk '{print $2+0}')
          _hw_shadow_cnt=$(printf '%s' "$_hw_summary" | awk '{print $3+0}')
          _hw_active_cnt=$(printf '%s' "$_hw_summary" | awk '{print $4+0}')

          _hw_keys_json=$(awk -F "$VDKV_US" -v in_omk="$_in_omk" -v af="$_td/omk_aliases.txt" '
            function algo_name(id) {
              if (id == 1) return "RSA"
              if (id == 3) return "EC"
              if (id == 32) return "AES"
              if (id == 33) return "3DES"
              if (id == 128) return "HMAC"
              return "UNKNOWN"
            }
            function sec_name(sl) {
              if (sl == 2) return "STRONGBOX"
              if (sl == 1) return "TEE"
              if (sl == 0) return "SOFTWARE"
              return "TEE"
            }
            BEGIN {
              while ((getline al < af) > 0) {
                if (al != "") omk_al[al] = 1
              }
              close(af)
              printf "["; first = 1
            }
            NF >= 7 {
              raw_alias = $2
              alias = raw_alias
              gsub(/\\/, "\\\\", alias)
              gsub(/"/, "\\\"", alias)
              gsub(/\t/, "\\t", alias)
              is_sb = ($4 + 0 == 1) ? 1 : 0
              sl = $5 + 0
              aid = $6 + 0
              is_sh = (in_omk == "true" && !is_sb && raw_alias != "" && (raw_alias in omk_al)) ? 1 : 0
              if (!first) printf ","
              printf "{\"id\":%s,\"alias\":\"%s\",\"state\":%s,\"is_strongbox\":%s,\"security_level\":\"%s\",\"algorithm_id\":%d,\"algorithm\":\"%s\",\"key_size\":%d,\"shadowed_by_omk\":%s}",
                $1, alias, $3 + 0, (is_sb ? "true" : "false"), sec_name(sl), aid, algo_name(aid), $7 + 0, (is_sh ? "true" : "false")
              first = 0
            }
            END { printf "]" }
          ' "$_td/hw_rows.txt")
        fi
      fi
    fi
  fi

  # 3. Inspect AccountManager accounts for <pkg>
  _acct_types=$(vdkv_discover_account_types "$_pkg")
  _acct_cnt=0
  if [ -n "$_acct_types" ] && [ -f "$VDKV_ACCOUNTS_CE_DB" ] && vdkv_sqlite_snapshot "$VDKV_ACCOUNTS_CE_DB" "$_td/ce.db"; then
    _has_ac=$(vdkv_sqlite3 "$_td/ce.db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='accounts';" 2>/dev/null)
    if [ "$_has_ac" = "1" ]; then
      _in_list=""
      _old_ifs="$IFS"
      IFS='
'
      for _at in $_acct_types; do
        [ -n "$_at" ] || continue
        _qt=$(vdkv_sql_quote "$_at")
        _in_list="${_in_list}${_in_list:+,}${_qt}"
      done
      IFS="$_old_ifs"
      if [ -n "$_in_list" ]; then
        _ac=$(vdkv_sqlite3 "$_td/ce.db" "SELECT COUNT(*) FROM accounts WHERE type IN (${_in_list});" 2>/dev/null)
        vdkv_validate_uint "$_ac" && _acct_cnt="$_ac"
      fi
    fi
  fi
  _acct_types_json=$(printf '%s\n' "$_acct_types" | vdkv_json_string_array_from_lines)

  rm -rf "$_td"

  # 4. Determine Vector Recommendation, Readiness & Bilingual Advice
  _vec_rec="false"
  if [ "$_hw_sb_cnt" -gt 0 ] || [ "$_omk_super_cnt" -gt 0 ]; then
    _vec_rec="true"
  fi

  _vec_adv_en=""
  _vec_adv_ar=""
  if [ "$_prot" = "true" ]; then
    _vec_adv_en="Keep Vector (StrongBox Strip) OFF for protected GMS packages."
    _vec_adv_ar="أبقِ Vector (إزالة StrongBox) مطفأً لحزم GMS المحمية."
  elif [ "$_vec_rec" = "true" ]; then
    if [ "$_in_vec" = "true" ]; then
      _vec_adv_en="Vector (StrongBox Strip) is ON and recommended for this app (StrongBox or LSKF keys detected)."
      _vec_adv_ar="خيار Vector (إزالة StrongBox) مفعّل وموصى به لهذا التطبيق (تم رصد مفاتيح StrongBox أو مقيدة بالقفل)."
    else
      _vec_adv_en="Recommended: enable Vector (StrongBox Strip) for this app because StrongBox or LSKF-bound keys were detected."
      _vec_adv_ar="موصى به: فعّل خيار Vector (إزالة StrongBox) لهذا التطبيق لأنه يستخدم مفاتيح StrongBox أو مقيدة بقفل الشاشة."
    fi
  else
    if [ "$_in_vec" = "true" ]; then
      _vec_adv_en="Optional: 0 StrongBox/LSKF keys detected. You can turn Vector OFF to run pure OMK-only mode with zero Xposed injection."
      _vec_adv_ar="اختياري: لم تُرصد مفاتيح StrongBox أو مقيدة بالقفل. يمكنك إطفاء Vector لتشغيل التطبيق بـ OMK فقط دون أي حقن Xposed."
    else
      _vec_adv_en="OMK-only mode recommended (0 StrongBox/LSKF keys detected — no Xposed injection needed)."
      _vec_adv_ar="وضع OMK فقط كافٍ وموصى به (0 مفاتيح StrongBox/مقيدة بالقفل — لا حاجة لحقن Xposed)."
    fi
  fi

  _readiness="not_in_omk"
  _advice_en=""
  _advice_ar=""

  if [ "$_in_omk" != "true" ]; then
    _readiness="not_in_omk"
    if [ "$_prot" = "true" ]; then
      _advice_en="Protected Google Play / GMS package. Keep out of OhMyKeymint & Vector to preserve ROM built-in PIF / TrickyStore."
      _advice_ar="حزمة محمية تابعة لخدمات Google Play / GMS. أبقها خارج OhMyKeymint و Vector للحفاظ على PIF و TrickyStore المدمجين في الروم."
    elif [ "$_hw_sb_cnt" -gt 0 ]; then
      _advice_en="Not in OhMyKeymint yet (${_hw_sb_cnt} StrongBox key(s) detected). Enable both OMK and Vector (StrongBox Strip), then clear app data and log in once."
      _advice_ar="التطبيق غير مضاف إلى OhMyKeymint بعد (تم رصد ${_hw_sb_cnt} مفتاح StrongBox). فعّل كلاً من OMK و Vector (إزالة StrongBox)، ثم امسح بيانات التطبيق وسجّل الدخول مرة واحدة."
    else
      _advice_en="Not in OhMyKeymint yet. Enable OMK (keep Vector OFF unless StrongBox/LSKF keys appear), then clear app data and log in once so keys are stored portably."
      _advice_ar="التطبيق غير مضاف إلى OhMyKeymint بعد. فعّل OMK (وأبقِ Vector مطفأً إلا إذا ظهرت مفاتيح StrongBox/مقيدة بالقفل)، ثم امسح بيانات التطبيق وسجّل الدخول مرة واحدة."
    fi
  elif [ "$_hw_active_cnt" -gt 0 ] || [ "$_omk_super_cnt" -gt 0 ]; then
    _readiness="needs_regen"
    if [ "$_hw_sb_cnt" -gt 0 ] || [ "$_omk_super_cnt" -gt 0 ]; then
      _advice_en="App has ${_hw_sb_cnt} StrongBox key(s) and ${_omk_super_cnt} LSKF super-encrypted OMK key(s) (${_hw_active_cnt} active HW key(s)). Enable Vector (StrongBox Strip), then Clear App Data and re-login once."
      _advice_ar="التطبيق يملك ${_hw_sb_cnt} مفتاح StrongBox و ${_omk_super_cnt} مفتاح مشفّر بقفل الشاشة في OMK (${_hw_active_cnt} مفتاح هاردوير نشط). فعّل Vector (إزالة StrongBox) لهذا التطبيق، ثم امسح بياناته وسجّل الدخول مرة واحدة."
    else
      _advice_en="App is in OhMyKeymint, but ${_hw_active_cnt} key(s) still live in Hardware TEE (created before adding to OMK). Clear App Data and re-login once to regenerate portable keys in OMK (OMK-only is enough)."
      _advice_ar="التطبيق مضاف إلى OhMyKeymint، لكن لا يزال لديه ${_hw_active_cnt} مفتاح/مفاتيح نشطة داخل Hardware TEE (أُنشئت قبل الإضافة). امسح بيانات التطبيق وسجّل الدخول مرة واحدة لإعادة توليدها داخل OMK (لا حاجة لـ Vector)."
    fi
  else
    _readiness="ready"
    if [ "$_omk_key_cnt" -gt 0 ]; then
      if [ "$_hw_shadow_cnt" -gt 0 ]; then
        _advice_en="Ready for Format Data & ROM changes! ${_omk_key_cnt} portable key(s) in OhMyKeymint (${_hw_shadow_cnt} legacy Hardware TEE key(s) share the same alias and are safely shadowed by OMK)."
        _advice_ar="جاهز للفرمتة وتغيير الروم! يوجد ${_omk_key_cnt} مفتاح قابل للنقل داخل OhMyKeymint (ملاحظة: ${_hw_shadow_cnt} مفتاح قديم في الهاردوير بنفس الاسم محجوب تماماً بواسطة OMK)."
      elif [ "$_in_vec" = "true" ]; then
        _advice_en="Ready for Format Data & ROM changes! ${_omk_key_cnt} portable key(s) in OhMyKeymint, 0 active Hardware TEE keys, 0 super-encrypted keys. Tip: Vector can be turned OFF if the app works fine without it."
        _advice_ar="جاهز تماماً للفرمتة وتغيير الروم! يوجد ${_omk_key_cnt} مفتاح قابل للنقل في OhMyKeymint و 0 مفاتيح هاردوير نشطة. نصيحة: يمكنك إطفاء Vector إن لم يحتج التطبيق لإزالة StrongBox."
      else
        _advice_en="Ready for Format Data & ROM changes! ${_omk_key_cnt} portable key(s) in OhMyKeymint (pure OMK-only mode, 0 Hardware TEE keys, 0 super-encrypted keys)."
        _advice_ar="جاهز تماماً للفرمتة وتغيير الروم! يوجد ${_omk_key_cnt} مفتاح قابل للنقل داخل OhMyKeymint (وضع OMK فقط دون حقن Xposed و 0 مفاتيح هاردوير)."
      fi
    else
      if [ "$_in_vec" = "true" ]; then
        _advice_en="In OhMyKeymint with 0 Keystore keys (no hardware-bound keys). Safe to back up; tip: you can turn Vector OFF to avoid unnecessary Xposed injection."
        _advice_ar="التطبيق مضاف إلى OhMyKeymint ولا توجد لديه مفاتيح Keystore بعد (0 مفاتيح هاردوير). آمن للنسخ الاحتياطي، وننصح بإطفاء Vector لتجنب حقن Xposed غير الضروري."
      else
        _advice_en="In OhMyKeymint (OMK-only, Vector OFF) with 0 Keystore keys. Safe to back up; if you have not logged in yet, log in and re-inspect."
        _advice_ar="التطبيق مضاف إلى OhMyKeymint (وضع OMK فقط دون Vector) ولا توجد لديه مفاتيح Keystore بعد. آمن للنسخ الاحتياطي، وإذا لم تسجّل الدخول بعد فسجّل الدخول ثم افحصه مجدداً."
      fi
    fi
  fi

  _uid_json="null"
  [ -n "$_uid" ] && _uid_json="$_uid"
  _ssaid_json="null"
  [ -n "$_ssaid" ] && _ssaid_json="\"$(vdkv_json_escape "$_ssaid")\""

  printf '{"ok":true,"package":"%s","installed":%s,"uid":%s,"in_omk":%s,"in_vector_scope":%s,"vector_cli_available":%s,"protected_gms":%s,"ssaid":%s,"omk_key_count":%s,"omk_super_encrypted_count":%s,"omk_keys":%s,"hw_key_count":%s,"hw_strongbox_count":%s,"hw_shadowed_count":%s,"hw_active_count":%s,"hw_keys":%s,"vector_recommended":%s,"vector_advice_en":"%s","vector_advice_ar":"%s","account_count":%s,"account_types":%s,"readiness":"%s","advice_en":"%s","advice_ar":"%s"}\n' \
    "$_pkg" "$_installed" "$_uid_json" "$_in_omk" "$_in_vec" "$_vec_avail" "$_prot" "$_ssaid_json" \
    "$_omk_key_cnt" "$_omk_super_cnt" "$_omk_keys_json" \
    "$_hw_key_cnt" "$_hw_sb_cnt" "$_hw_shadow_cnt" "$_hw_active_cnt" "$_hw_keys_json" \
    "$_vec_rec" "$(vdkv_json_escape "$_vec_adv_en")" "$(vdkv_json_escape "$_vec_adv_ar")" \
    "$_acct_cnt" "$_acct_types_json" \
    "$_readiness" "$(vdkv_json_escape "$_advice_en")" "$(vdkv_json_escape "$_advice_ar")"
  return 0
}

# Fast single-pass batch status across ALL installed apps (<100ms for 300+ apps!)
# Usage: omk_batch_status [--tsv|--json]
omk_batch_status() {
  _fmt="json"
  case "${1:-}" in
    --tsv)  _fmt="tsv" ;;
    --json|"") _fmt="json" ;;
    *)
      printf '{"ok":false,"error":"invalid_format","message":"Use --tsv or --json"}\n'
      return 1
      ;;
  esac

  _td=$(vdkv_mktemp_dir "vdkv_batch") || return 1
  omk_read_scoop_lines "$VDKV_OMK_DIR/injector.toml" > "$_td/scoop.txt"
  omk_vector_list_scope > "$_td/vec.txt"

  : > "$_td/omk_counts.txt"
  : > "$_td/omk_aliases.tsv"
  if [ -f "$VDKV_OMK_KEYMASTER_DB" ] && vdkv_sqlite_snapshot "$VDKV_OMK_KEYMASTER_DB" "$_td/omk.db"; then
    _h=$(vdkv_sqlite3 "$_td/omk.db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='keyentry';" 2>/dev/null)
    if [ "$_h" = "1" ]; then
      _hbe=$(vdkv_sqlite3 "$_td/omk.db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='blobentry';" 2>/dev/null)
      _hbm=$(vdkv_sqlite3 "$_td/omk.db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='blobmetadata';" 2>/dev/null)
      if [ "$_hbe" = "1" ] && [ "$_hbm" = "1" ]; then
        vdkv_sqlite3 -separator ' ' "$_td/omk.db" "
          SELECT k.namespace, COUNT(*),
                 SUM(CASE WHEN EXISTS(
                   SELECT 1 FROM blobentry b JOIN blobmetadata m ON m.blobentryid = b.id
                   WHERE b.keyentryid = k.id
                     AND ((m.tag = 0 AND m.data IS NOT NULL AND CAST(m.data AS INTEGER) != 0) OR m.tag IN (1, 2, 3))
                 ) THEN 1 ELSE 0 END)
          FROM keyentry k WHERE k.domain = 0 AND k.namespace >= 10000
          GROUP BY k.namespace;
        " > "$_td/omk_counts.txt" 2>/dev/null || true
      else
        vdkv_sqlite3 -separator ' ' "$_td/omk.db" "
          SELECT namespace, COUNT(*), 0 FROM keyentry WHERE domain = 0 AND namespace >= 10000 GROUP BY namespace;
        " > "$_td/omk_counts.txt" 2>/dev/null || true
      fi
      vdkv_sqlite3 -separator "$VDKV_US" "$_td/omk.db" "
        SELECT namespace, replace(replace(COALESCE(CAST(alias AS TEXT), ''), char(10), ' '), char(13), '')
        FROM keyentry WHERE domain = 0 AND namespace >= 10000;
      " > "$_td/omk_aliases.tsv" 2>/dev/null || true
    fi
  fi

  : > "$_td/hw_rows.tsv"
  if [ -f "$VDKV_SYS_KEYSTORE_DB" ] && vdkv_sqlite_snapshot "$VDKV_SYS_KEYSTORE_DB" "$_td/sys.db"; then
    _h=$(vdkv_sqlite3 "$_td/sys.db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='keyentry';" 2>/dev/null)
    if [ "$_h" = "1" ]; then
      _hkp=$(vdkv_sqlite3 "$_td/sys.db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='keyparameter';" 2>/dev/null)
      _hkp_sl=""
      if [ "$_hkp" = "1" ]; then
        _hkp_sl=$(vdkv_sqlite3 "$_td/sys.db" "PRAGMA table_info(keyparameter);" 2>/dev/null | awk -F'|' '$2 == "security_level" { print 1; exit }')
      fi
      _sb_col="0"
      [ "$_hkp_sl" = "1" ] && _sb_col="CASE WHEN EXISTS(SELECT 1 FROM keyparameter p WHERE p.keyentryid = k.id AND p.security_level = 2) THEN 1 ELSE 0 END"
      vdkv_sqlite3 -separator "$VDKV_US" "$_td/sys.db" "
        SELECT k.namespace,
               replace(replace(COALESCE(CAST(k.alias AS TEXT), ''), char(10), ' '), char(13), ''),
               ${_sb_col}
        FROM keyentry k WHERE k.domain = 0 AND k.namespace >= 10000;
      " > "$_td/hw_rows.tsv" 2>/dev/null || true
    fi
  fi

  : > "$_td/acct_counts.txt"
  if [ -f "$VDKV_ACCOUNTS_CE_DB" ] && vdkv_sqlite_snapshot "$VDKV_ACCOUNTS_CE_DB" "$_td/ce.db"; then
    _h=$(vdkv_sqlite3 "$_td/ce.db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='accounts';" 2>/dev/null)
    if [ "$_h" = "1" ]; then
      vdkv_sqlite3 -separator ' ' "$_td/ce.db" "
        SELECT type, COUNT(*) FROM accounts GROUP BY type;
      " > "$_td/acct_counts.txt" 2>/dev/null || true
    fi
  fi

  : > "$_td/pkgs.txt"
  if [ -r "$VDKV_PACKAGES_LIST" ]; then
    awk '$2 ~ /^[0-9]+$/ { print $1, $2 }' "$VDKV_PACKAGES_LIST" > "$_td/pkgs.txt" 2>/dev/null || true
  fi

  awk -v fmt="$_fmt" -v us="$VDKV_US" \
      -v f1="$_td/scoop.txt" -v f2="$_td/vec.txt" -v f3="$_td/omk_counts.txt" \
      -v f4="$_td/hw_rows.tsv" -v f5="$_td/acct_counts.txt" -v f6="$_td/pkgs.txt" \
      -v f7="$_td/omk_aliases.tsv" '
    BEGIN {
      while ((getline line < f1) > 0) { split(line, a); if (a[1] != "") scoop[a[1]] = 1 }
      close(f1)
      while ((getline line < f2) > 0) { split(line, a); if (a[1] != "") vec[a[1]] = 1 }
      close(f2)
      while ((getline line < f3) > 0) { split(line, a); if (a[1] != "") { omk_k[a[1]] = a[2] + 0; omk_s[a[1]] = a[3] + 0 } }
      close(f3)
      while ((getline line < f7) > 0) {
        n = split(line, a, us)
        if (n >= 2 && a[1] != "" && a[2] != "") omk_al[a[1] us a[2]] = 1
      }
      close(f7)
      while ((getline line < f4) > 0) {
        n = split(line, a, us)
        if (n >= 3 && a[1] != "") {
          u = a[1]; al = a[2]; sb = a[3] + 0
          hw_tot[u]++
          if (sb == 1) hw_sb[u]++
          if (sb == 0 && al != "" && ((u us al) in omk_al)) {
            hw_sh[u]++
          } else {
            hw_unsh[u]++
          }
        }
      }
      close(f4)
      while ((getline line < f5) > 0) { split(line, a); if (a[1] != "") acct[a[1]] = a[2] + 0 }
      close(f5)
      first_json = 0
      while ((getline line < f6) > 0) {
        split(line, a)
        pkg = a[1]; uid = a[2]
        if (pkg == "" || (pkg in seen_pkg)) continue
        seen_pkg[pkg] = 1
        in_o = (pkg in scoop) ? 1 : 0
        in_v = (pkg in vec) ? 1 : 0
        ok = (uid in omk_k) ? omk_k[uid] : 0
        os = (uid in omk_s) ? omk_s[uid] : 0
        hk = (uid in hw_tot) ? hw_tot[uid] : 0
        hsb = (uid in hw_sb) ? hw_sb[uid] : 0
        hsh = (in_o && (uid in hw_sh)) ? hw_sh[uid] : 0
        hact = in_o ? ((uid in hw_unsh) ? hw_unsh[uid] : 0) : hk
        ac = (pkg in acct) ? acct[pkg] : 0
        vrec = (hsb > 0 || os > 0) ? 1 : 0
        if (!in_o) r = "not_in_omk"
        else if (hact > 0 || os > 0) r = "needs_regen"
        else r = "ready"
        if (fmt == "tsv") {
          printf "%s\t%d\t%d\t%d\t%d\t%d\t%s\n", pkg, in_o, ok, hact, ac, in_v, r
        } else {
          if (first_json == 0) { printf "{\"ok\":true,\"apps\":{"; first_json = 1 }
          else printf ","
          printf "\"%s\":{\"in_omk\":%s,\"omk_keys\":%d,\"omk_super_encrypted\":%d,\"hw_keys\":%d,\"hw_active\":%d,\"hw_shadowed\":%d,\"hw_strongbox\":%d,\"accounts\":%d,\"in_vector\":%s,\"vector_recommended\":%s,\"readiness\":\"%s\"}",
            pkg, (in_o ? "true" : "false"), ok, os, hk, hact, hsh, hsb, ac, (in_v ? "true" : "false"), (vrec ? "true" : "false"), r
        }
      }
      close(f6)
      if (fmt == "json") {
        if (first_json == 0) printf "{\"ok\":true,\"apps\":{}}\n"
        else printf "}}\n"
      }
    }
  ' </dev/null

  rm -rf "$_td"
  return 0
}

vdkv_omk_main() {
  _cmd="${1:-}"
  [ -n "$_cmd" ] && shift
  case "$_cmd" in
    status|omk_status|omk-status)       omk_status "$@" ;;
    list|omk_list|omk-list)             omk_list "$@" ;;
    add|omk_add|omk-add)                omk_add "$@" ;;
    remove|rm|omk_remove|omk-remove)    omk_remove "$@" ;;
    vector-add|vector_add)              omk_vector_add "$@" ;;
    vector-remove|vector_remove|vector-rm) omk_vector_remove "$@" ;;
    vector-list|vector_list)            omk_vector_list "$@" ;;
    reload|omk_reload|omk-reload)       omk_reload "$@" ;;
    inspect|omk_inspect|omk-inspect)    omk_inspect "$@" ;;
    batch-status|batch|omk_batch_status) omk_batch_status "$@" ;;
    batch-tsv)                          omk_batch_status --tsv ;;
    *)
      printf '{"ok":false,"error":"unknown_command","usage":"vdkv-omk.sh <status|list|add|remove|vector-add|vector-remove|vector-list|reload|inspect|batch-status|batch-tsv> [args]"}\n'
      return 1
      ;;
  esac
}

if [ "${VDKV_OMK_LIB_ONLY:-0}" != "1" ]; then
  case "$(basename -- "$0" 2>/dev/null)" in
    vdkv-omk.sh)
      vdkv_omk_main "$@"
      exit $?
      ;;
  esac
fi
