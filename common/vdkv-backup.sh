#!/system/bin/sh
# ==============================================================================
#  VD-KeyVault :: Multi-Snapshot Granular Backup & Restore Engine
#  File: common/vdkv-backup.sh
#  100% POSIX / Android mksh compatible (zero Python dependency, LF-only).
#  Supports BOTH VD-KeyVault multi-snapshots AND Neo Backup legacy snapshots.
# ==============================================================================

_vb_self_dir=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
if [ -z "${VDKV_MODDIR:-}" ]; then
  if [ -n "${MODDIR:-}" ]; then
    VDKV_MODDIR="$MODDIR"
  else
    case "$_vb_self_dir" in
      */common) VDKV_MODDIR="${_vb_self_dir%/common}" ;;
      *)        VDKV_MODDIR="/data/adb/modules/vd_keyvault" ;;
    esac
  fi
fi

# Source storage library for shared validation, JSON escaping, config & paths
if [ -f "$VDKV_MODDIR/common/vdkv-storage.sh" ]; then
  VDKV_STORAGE_LIB_ONLY=1 . "$VDKV_MODDIR/common/vdkv-storage.sh"
elif [ -f "$_vb_self_dir/vdkv-storage.sh" ]; then
  VDKV_STORAGE_LIB_ONLY=1 . "$_vb_self_dir/vdkv-storage.sh"
fi

vdkv_backup_init_env() {
  VDKV_POST_FS_SCRIPT="${VDKV_POST_FS_SCRIPT:-/data/adb/post-fs-data.d/99-vdkv-apply.sh}"
  VDKV_PACKAGES_LIST="${VDKV_PACKAGES_LIST:-/data/system/packages.list}"
  VDKV_OMK_DIR="${VDKV_OMK_DIR:-/data/misc/keystore/omk}"
  if [ -z "${VDKV_DATA_CE_ROOT:-}" ]; then
    if [ -d "/data/user/0" ]; then
      VDKV_DATA_CE_ROOT="/data/user/0"
    else
      VDKV_DATA_CE_ROOT="/data/data"
    fi
  fi
  VDKV_DATA_DE_ROOT="${VDKV_DATA_DE_ROOT:-/data/user_de/0}"
  VDKV_EXT_DATA_ROOT="${VDKV_EXT_DATA_ROOT:-/sdcard/Android/data}"
  VDKV_EXT_OBB_ROOT="${VDKV_EXT_OBB_ROOT:-/sdcard/Android/obb}"
  VDKV_EXT_MEDIA_ROOT="${VDKV_EXT_MEDIA_ROOT:-/sdcard/Android/media}"
}

vdkv_backup_init_env

# --- Isolated Android Framework & Bundled Binary Wrappers ---------------------
# Android app_process tools MUST run without Termux LD_LIBRARY_PATH/LD_PRELOAD.
vdkv_pm() {
  if [ -n "${VDKV_PM_CMD:-}" ]; then
    "$VDKV_PM_CMD" "$@"
    return $?
  fi
  if [ -x /system/bin/env ] && [ -x /system/bin/pm ]; then
    /system/bin/env -u LD_LIBRARY_PATH -u LD_PRELOAD PATH=/system/bin:/system_ext/bin:/vendor/bin:/product/bin /system/bin/pm "$@"
    return $?
  fi
  pm "$@"
}

vdkv_am() {
  if [ -n "${VDKV_AM_CMD:-}" ]; then
    "$VDKV_AM_CMD" "$@"
    return $?
  fi
  if [ -x /system/bin/env ] && [ -x /system/bin/am ]; then
    /system/bin/env -u LD_LIBRARY_PATH -u LD_PRELOAD PATH=/system/bin:/system_ext/bin:/vendor/bin:/product/bin /system/bin/am "$@"
    return $?
  fi
  command -v am >/dev/null 2>&1 && am "$@"
}

vdkv_dumpsys() {
  if [ -n "${VDKV_DUMPSYS_CMD:-}" ]; then
    "$VDKV_DUMPSYS_CMD" "$@"
    return $?
  fi
  if [ -x /system/bin/env ] && [ -x /system/bin/dumpsys ]; then
    /system/bin/env -u LD_LIBRARY_PATH -u LD_PRELOAD PATH=/system/bin:/system_ext/bin:/vendor/bin:/product/bin /system/bin/dumpsys "$@"
    return $?
  fi
  command -v dumpsys >/dev/null 2>&1 && dumpsys "$@"
}

vdkv_tar() {
  if [ -n "${VDKV_TAR_BIN:-}" ] && [ -x "$VDKV_TAR_BIN" ]; then
    "$VDKV_TAR_BIN" "$@"
    return $?
  fi
  if vdkv_is_arm64 && [ -x "$VDKV_BIN_DIR/tar" ]; then
    LD_LIBRARY_PATH="$VDKV_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$VDKV_BIN_DIR/tar" "$@"
    return $?
  fi
  if command -v tar >/dev/null 2>&1; then
    tar "$@"
    return $?
  fi
  _bb=$(vdkv_find_busybox 2>/dev/null || true)
  if [ -n "$_bb" ]; then
    "$_bb" tar "$@"
    return $?
  fi
  toybox tar "$@"
}

vdkv_has_zstd() {
  if [ -n "${VDKV_ZSTD_BIN:-}" ] && [ -x "$VDKV_ZSTD_BIN" ]; then
    return 0
  fi
  if vdkv_is_arm64 && [ -x "$VDKV_BIN_DIR/zstd" ]; then
    return 0
  fi
  command -v zstd >/dev/null 2>&1
}

vdkv_zstd() {
  if [ -n "${VDKV_ZSTD_BIN:-}" ] && [ -x "$VDKV_ZSTD_BIN" ]; then
    "$VDKV_ZSTD_BIN" "$@"
    return $?
  fi
  if vdkv_is_arm64 && [ -x "$VDKV_BIN_DIR/zstd" ]; then
    LD_LIBRARY_PATH="$VDKV_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$VDKV_BIN_DIR/zstd" "$@"
    return $?
  fi
  zstd "$@"
}

vdkv_gzip() {
  if [ -n "${VDKV_GZIP_BIN:-}" ] && [ -x "$VDKV_GZIP_BIN" ]; then
    "$VDKV_GZIP_BIN" "$@"
    return $?
  fi
  if vdkv_is_arm64 && [ -x "$VDKV_BIN_DIR/gzip" ]; then
    LD_LIBRARY_PATH="$VDKV_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$VDKV_BIN_DIR/gzip" "$@"
    return $?
  fi
  if command -v gzip >/dev/null 2>&1; then
    gzip "$@"
    return $?
  fi
  _bb=$(vdkv_find_busybox 2>/dev/null || true)
  [ -n "$_bb" ] && "$_bb" gzip "$@" && return 0
  toybox gzip "$@"
}

vdkv_sha256_file() {
  _sf="$1"
  [ -f "$_sf" ] || return 1
  if [ -n "${VDKV_SHA256_BIN:-}" ] && [ -x "$VDKV_SHA256_BIN" ]; then
    "$VDKV_SHA256_BIN" "$_sf" 2>/dev/null | awk '{print tolower($1); exit}'
    return 0
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$_sf" 2>/dev/null | awk '{print tolower($1); exit}'
    return 0
  fi
  if vdkv_is_arm64 && [ -x "$VDKV_BIN_DIR/openssl" ]; then
    LD_LIBRARY_PATH="$VDKV_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
      "$VDKV_BIN_DIR/openssl" dgst -sha256 -r "$_sf" 2>/dev/null | awk '{print tolower($1); exit}'
    return 0
  fi
  if command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$_sf" 2>/dev/null | awk '{print tolower($NF); exit}'
    return 0
  fi
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$_sf" 2>/dev/null | awk '{print tolower($1); exit}'
    return 0
  fi
  _bb=$(vdkv_find_busybox 2>/dev/null || true)
  if [ -n "$_bb" ]; then
    "$_bb" sha256sum "$_sf" 2>/dev/null | awk '{print tolower($1); exit}'
    return 0
  fi
  return 1
}

vdkv_file_size() {
  _fs_f="$1"
  [ -f "$_fs_f" ] || { printf '0\n'; return 1; }
  _fs_v=$(stat -c %s "$_fs_f" 2>/dev/null || true)
  if vdkv_validate_uint "$_fs_v"; then
    printf '%s\n' "$_fs_v"
    return 0
  fi
  _fs_v=$(wc -c < "$_fs_f" 2>/dev/null | tr -dc '0-9')
  printf '%s\n' "${_fs_v:-0}"
}

vdkv_restorecon() {
  _rc_p="$1"
  [ -e "$_rc_p" ] || return 0
  if [ -n "${VDKV_RESTORECON_BIN:-}" ]; then
    "$VDKV_RESTORECON_BIN" -R "$_rc_p" >/dev/null 2>&1 || true
    return 0
  fi
  if [ "$(id -u 2>/dev/null || echo 1)" = "0" ]; then
    if [ -x /system/bin/restorecon ]; then
      /system/bin/restorecon -R "$_rc_p" >/dev/null 2>&1 || true
    elif command -v restorecon >/dev/null 2>&1; then
      restorecon -R "$_rc_p" >/dev/null 2>&1 || true
    fi
  fi
  return 0
}

vdkv_norm_bool01() {
  case "$1" in
    1|true|TRUE|yes|YES|on|ON) printf '1\n' ;;
    0|false|FALSE|no|NO|off|OFF|"") printf '0\n' ;;
    *) return 1 ;;
  esac
}

vdkv_log_msg() {
  _lf="$1"
  shift
  [ -n "$_lf" ] || return 0
  _ts=$(date -u +%H:%M:%S 2>/dev/null || echo "00:00:00")
  printf '[%s] %s\n' "$_ts" "$*" >> "$_lf" 2>/dev/null || true
}

# Resolve package UID from /data/system/packages.list or pm list packages -U
vdkv_resolve_pkg_uid() {
  _rpkg="$1"
  vdkv_validate_pkg "$_rpkg" || return 1
  if [ -r "$VDKV_PACKAGES_LIST" ]; then
    _u=$(awk -v p="$_rpkg" '$1 == p && $2 ~ /^[0-9]+$/ { print $2; exit }' "$VDKV_PACKAGES_LIST" 2>/dev/null)
    if vdkv_validate_uint "$_u"; then
      printf '%s\n' "$_u"
      return 0
    fi
  fi
  _u=$(vdkv_pm list packages -U "$_rpkg" 2>/dev/null | awk -v p="$_rpkg" '
    {
      sub(/\r$/, "")
      if (match($0, /^package:[^ ]+ uid:[0-9]+/)) {
        line = $0
        sub(/^package:/, "", line)
        pkg = line
        sub(/ uid:.*$/, "", pkg)
        if (pkg == p) {
          uid = line
          sub(/^.* uid:/, "", uid)
          sub(/[, ].*$/, "", uid)
          if (uid ~ /^[0-9]+$/) { print uid; exit }
        }
      }
    }
  ')
  if vdkv_validate_uint "$_u"; then
    printf '%s\n' "$_u"
    return 0
  fi
  return 1
}

# Resolve versionName and versionCode for a single package during backup (never used in list_apps)
vdkv_get_pkg_version() {
  _gpkg="$1"
  _out=$(vdkv_dumpsys package "$_gpkg" 2>/dev/null | awk '
    /versionCode=/ && vc == "" {
      s = $0
      sub(/^.*versionCode=/, "", s)
      sub(/[^0-9].*$/, "", s)
      if (s ~ /^[0-9]+$/) vc = s
    }
    /versionName=/ && vn == "" {
      s = $0
      sub(/^.*versionName=/, "", s)
      gsub(/\r/, "", s)
      sub(/[ \t]*$/, "", s)
      vn = s
    }
    vc != "" && vn != "" { exit }
    END {
      if (vc == "") vc = "0"
      printf "%s\t%s\n", vn, vc
    }
  ')
  printf '%s\n' "${_out:-	0}"
}

# --- list_apps [--filter all|user|system|omk|backed_up] [--root <dir>] --------
# Fast single-pass inventory: zero per-app dumpsys loops, zero app_process DEX!
list_apps() {
  _filter="all"
  _req_root=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --filter)
        shift
        _filter="${1:-all}"
        ;;
      --root|--backup-root)
        shift
        _req_root="${1:-}"
        ;;
      *)
        vdkv_json_error "unknown_option" "Unknown list-apps option: $1"
        return 1
        ;;
    esac
    shift
  done

  case "$_filter" in
    all|user|system|omk|backed_up|has_backup) ;;
    *)
      vdkv_json_error "invalid_filter" "Filter must be all, user, system, omk, or backed_up"
      return 1
      ;;
  esac

  if [ -z "$_req_root" ]; then
    _req_root=$(storage_get_backup_root)
  fi
  _lroot=$(storage_sanitize_path "$_req_root") || {
    vdkv_json_error "invalid_path" "Invalid backup root path"
    return 1
  }
  _proot=$(storage_to_phys_path "$_lroot")

  _td=$(vdkv_mktemp_dir "vdkv_listapps") || {
    vdkv_json_error "tmp_failed" "Unable to create temp directory"
    return 1
  }

  # 1. Single-pass pm list packages -f -U & -3 (user apps)
  vdkv_pm list packages -f -U 2>/dev/null > "$_td/pm_all.txt" || true
  vdkv_pm list packages -3 2>/dev/null > "$_td/pm_user.txt" || true

  # Fallback if pm unavailable (e.g. partial test env) using packages.list
  if [ ! -s "$_td/pm_all.txt" ] && [ -r "$VDKV_PACKAGES_LIST" ]; then
    awk '$2 ~ /^[0-9]+$/ { printf "package:=%s uid:%s\n", $1, $2 }' "$VDKV_PACKAGES_LIST" > "$_td/pm_all.txt" 2>/dev/null || true
  fi

  # 2. Single-pass OMK batch status (if vdkv-omk.sh is available)
  : > "$_td/omk_tsv.txt"
  if [ -f "$VDKV_MODDIR/common/vdkv-omk.sh" ]; then
    sh "$VDKV_MODDIR/common/vdkv-omk.sh" batch-tsv > "$_td/omk_tsv.txt" 2>/dev/null || true
  fi
  # Lightweight injector.toml scoop fallback in case omk batch-tsv returned empty
  : > "$_td/omk_scoop.txt"
  if [ ! -s "$_td/omk_tsv.txt" ] && [ -r "$VDKV_OMK_DIR/injector.toml" ]; then
    awk '
      /^[ \t]*scoop[ \t]*=[ \t]*\[/ { in_s = 1 }
      in_s {
        line = $0
        while (match(line, /"[a-zA-Z][a-zA-Z0-9_.]*"/)) {
          p = substr(line, RSTART + 1, RLENGTH - 2)
          print p
          line = substr(line, RSTART + RLENGTH)
        }
        if (index($0, "]") > 0) in_s = 0
      }
    ' "$VDKV_OMK_DIR/injector.toml" > "$_td/omk_scoop.txt" 2>/dev/null || true
  fi

  # 3. Single-pass backup folder snapshot count & latest snapshot per package
  : > "$_td/bkp_tsv.txt"
  if [ -d "$_proot" ]; then
    for _pd in "$_proot"/*; do
      [ -d "$_pd" ] || continue
      _bp="${_pd##*/}"
      vdkv_validate_pkg "$_bp" || continue
      _scnt=0
      _latest=""
      for _sd in "$_pd"/*; do
        [ -d "$_sd" ] || continue
        _sid="${_sd##*/}"
        vdkv_validate_snap_id "$_sid" || continue
        if [ -f "$_sd/manifest.json" ] || [ -f "$_pd/${_sid}.properties" ] || \
           [ -f "$_sd/data.tar.zst" ] || [ -f "$_sd/data.tar.gz" ] || [ -f "$_sd/data.tar" ] || \
           [ -f "$_sd/base.apk" ]; then
          _scnt=$((_scnt + 1))
          if [ -z "$_latest" ] || [ "$_sid" \> "$_latest" ]; then
            _latest="$_sid"
          fi
        fi
      done
      if [ "$_scnt" -gt 0 ]; then
        printf '%s\t%d\t%s\n' "$_bp" "$_scnt" "$_latest" >> "$_td/bkp_tsv.txt"
      fi
    done
  fi

  # 4. Merge everything in ONE POSIX awk pass (no ARGIND, 100% nawk/toybox/gawk safe)
  awk -v filter="$_filter" -v lroot="$_lroot" \
      -v f_user="$_td/pm_user.txt" \
      -v f_omk="$_td/omk_tsv.txt" \
      -v f_scoop="$_td/omk_scoop.txt" \
      -v f_bkp="$_td/bkp_tsv.txt" \
      -v f_all="$_td/pm_all.txt" '
    function jesc(s) {
      gsub(/\\/, "\\\\", s)
      gsub(/"/, "\\\"", s)
      gsub(/\r/, "\\r", s)
      gsub(/\t/, "\\t", s)
      return s
    }
    function derive_name(pkg,    n, segs, seg, i, out) {
      n = split(pkg, segs, ".")
      seg = segs[n]
      if ((seg == "android" || seg == "app" || seg == "mobile" || seg == "client") && n >= 2) {
        seg = segs[n - 1]
      }
      gsub(/_+/, " ", seg)
      n = split(seg, w, " ")
      out = ""
      for (i = 1; i <= n; i++) {
        if (w[i] == "") continue
        out = (out != "" ? out " " : "") toupper(substr(w[i], 1, 1)) substr(w[i], 2)
      }
      return (out != "" ? out : pkg)
    }
    BEGIN {
      # Load user (3rd-party) packages
      while ((getline ln < f_user) > 0) {
        gsub(/\r/, "", ln)
        sub(/^package:/, "", ln)
        sub(/[ \t].*$/, "", ln)
        if (ln != "") is_user[ln] = 1
      }
      close(f_user)

      # Load OMK batch-tsv: pkg \t in_omk \t omk_keys \t hw_keys \t accounts \t in_vec \t readiness
      while ((getline ln < f_omk) > 0) {
        gsub(/\r/, "", ln)
        n = split(ln, a, "\t")
        if (n >= 7 && a[1] != "") {
          omk_in[a[1]] = a[2] + 0
          omk_k[a[1]]  = a[3] + 0
          hw_k[a[1]]   = a[4] + 0
          accts[a[1]]  = a[5] + 0
          vec_in[a[1]] = a[6] + 0
          rdy[a[1]]    = a[7]
        }
      }
      close(f_omk)

      # Fallback scoop list
      while ((getline ln < f_scoop) > 0) {
        gsub(/\r/, "", ln)
        if (ln != "" && !(ln in omk_in)) {
          omk_in[ln] = 1
          rdy[ln] = "ready"
        }
      }
      close(f_scoop)

      # Load backup snapshot counts
      while ((getline ln < f_bkp) > 0) {
        gsub(/\r/, "", ln)
        n = split(ln, a, "\t")
        if (n >= 2 && a[1] != "") {
          bkp_cnt[a[1]] = a[2] + 0
          bkp_lat[a[1]] = (n >= 3 ? a[3] : "")
        }
      }
      close(f_bkp)

      # Parse pm list packages -f -U
      # Format: package:/data/app/~~abc==/pkg-xyz==/base.apk=com.foo.bar uid:10355
      # MUST split on LAST "=" before " uid:" because /data/app/~~...== contains "="
      count = 0
      out_json = ""
      while ((getline ln < f_all) > 0) {
        gsub(/\r/, "", ln)
        if (substr(ln, 1, 8) != "package:") continue
        rest = substr(ln, 9)

        uid = 0
        pos_uid = index(rest, " uid:")
        if (pos_uid > 0) {
          u_raw = substr(rest, pos_uid + 5)
          sub(/[, \t].*$/, "", u_raw)
          if (u_raw ~ /^[0-9]+$/) uid = u_raw + 0
          rest = substr(rest, 1, pos_uid - 1)
        }

        # Find LAST "=" in rest
        eq_pos = 0
        for (i = length(rest); i >= 1; i--) {
          if (substr(rest, i, 1) == "=") {
            eq_pos = i
            break
          }
        }
        if (eq_pos == 0) continue
        apk_path = substr(rest, 1, eq_pos - 1)
        pkg = substr(rest, eq_pos + 1)
        if (pkg == "" || (pkg in seen)) continue
        seen[pkg] = 1

        sys = (pkg in is_user) ? 0 : ((apk_path ~ /^\/data\/app\//) ? 0 : 1)
        ino = (pkg in omk_in) ? omk_in[pkg] : 0
        ok  = (pkg in omk_k) ? omk_k[pkg] : 0
        hk  = (pkg in hw_k) ? hw_k[pkg] : 0
        ac  = (pkg in accts) ? accts[pkg] : 0
        inv = (pkg in vec_in) ? vec_in[pkg] : 0
        rd  = (pkg in rdy) ? rdy[pkg] : (ino ? "ready" : "not_in_omk")
        sc  = (pkg in bkp_cnt) ? bkp_cnt[pkg] : 0
        lat = (pkg in bkp_lat) ? bkp_lat[pkg] : ""

        if (filter == "user" && sys != 0) continue
        if (filter == "system" && sys != 1) continue
        if (filter == "omk" && ino != 1) continue
        if ((filter == "backed_up" || filter == "has_backup") && sc <= 0) continue

        count++
        if (count > 1) out_json = out_json ","
        out_json = out_json "{\"package\":\"" jesc(pkg) "\"," \
          "\"name\":\"" jesc(derive_name(pkg)) "\"," \
          "\"uid\":" uid "," \
          "\"apk_path\":\"" jesc(apk_path) "\"," \
          "\"is_system\":" (sys ? "true" : "false") "," \
          "\"in_omk\":" (ino ? "true" : "false") "," \
          "\"omk_keys\":" ok "," \
          "\"hw_keys\":" hk "," \
          "\"accounts\":" ac "," \
          "\"in_vector\":" (inv ? "true" : "false") "," \
          "\"readiness\":\"" jesc(rd) "\"," \
          "\"has_backup\":" (sc > 0 ? "true" : "false") "," \
          "\"snapshot_count\":" sc "," \
          "\"latest_backup\":\"" jesc(lat) "\"}"
      }
      close(f_all)

      printf "{\"ok\":true,\"filter\":\"%s\",\"backup_root\":\"%s\",\"count\":%d,\"apps\":[%s]}\n", \
        jesc(filter), jesc(lroot), count, out_json
    }
  '

  rm -rf "$_td"
  return 0
}

# --- Archive Create & Safe Extract Helpers ------------------------------------
# Archives contents of <src_dir> into <out_file> using <comp> (zstd|gzip|none),
# skipping excluded top-level names (e.g. cache, code_cache, lib) while preserving no_backup!
_vdkv_archive_dir() {
  _ad_src="$1"
  _ad_out="$2"
  _ad_comp="$3"
  _ad_excl_lib="${4:-0}"

  [ -d "$_ad_src" ] || return 1

  # Build top-level item list explicitly so cache/code_cache/lib are NEVER archived
  # across all tar implementations (GNU, toybox, busybox, BSD), while no_backup IS preserved.
  _items_file="$_ad_out.items.$$"
  : > "$_items_file"
  _has_items=0
  for _e in "$_ad_src"/* "$_ad_src"/.[!.]* "$_ad_src"/..?*; do
    [ -e "$_e" ] || [ -L "$_e" ] || continue
    _bn="${_e##*/}"
    case "$_bn" in
      .|..|cache|code_cache) continue ;;
      lib)
        [ "$_ad_excl_lib" = "1" ] && continue
        ;;
    esac
    printf '%s\n' "$_bn" >> "$_items_file"
    _has_items=1
  done

  if [ "$_has_items" = "0" ]; then
    rm -f "$_items_file"
    return 2
  fi

  # Construct tar command safely using positional parameters
  _rc=0
  _tmp_tar="$_ad_out.tmp.$$"
  _tar_err="$_ad_out.tarerr.$$"
  rm -f "$_tmp_tar" "$_tar_err" 2>/dev/null || true
  (
    cd "$_ad_src" || exit 1
    set --
    while IFS= read -r _it; do
      [ -n "$_it" ] && set -- "$@" "$_it"
    done < "$_items_file"
    case "$_ad_comp" in
      zstd)
        { vdkv_tar -cf - "$@" 2>/dev/null || : > "$_tar_err"; } | vdkv_zstd -q -T0 -3 -f -o "$_tmp_tar"
        ;;
      gzip)
        { vdkv_tar -cf - "$@" 2>/dev/null || : > "$_tar_err"; } | vdkv_gzip -c > "$_tmp_tar"
        ;;
      none)
        vdkv_tar -cf "$_tmp_tar" "$@" 2>/dev/null
        ;;
      *)
        exit 1
        ;;
    esac
  )
  _rc=$?
  rm -f "$_items_file"

  if [ "$_rc" -ne 0 ] || [ -f "$_tar_err" ] || [ ! -s "$_tmp_tar" ]; then
    rm -f "$_tmp_tar" "$_tar_err"
    return 1
  fi
  rm -f "$_tar_err"
  mv -f "$_tmp_tar" "$_ad_out"
  return 0
}

# Decompresses archive stream to stdout based on extension
_vdkv_cat_archive_tar() {
  _ca_file="$1"
  case "$_ca_file" in
    *.tar.zst) vdkv_zstd -dc "$_ca_file" ;;
    *.tar.gz|*.tgz) vdkv_gzip -dc "$_ca_file" ;;
    *.tar) cat "$_ca_file" ;;
    *) return 1 ;;
  esac
}

# Full compressed stream integrity test (catches CRC32/xxHash64 trailer bitrot masked by tar EOF)
_vdkv_test_archive_stream() {
  _ta_file="$1"
  [ -s "$_ta_file" ] || return 1
  case "$_ta_file" in
    *.tar.zst) vdkv_zstd -t "$_ta_file" >/dev/null 2>&1 ;;
    *.tar.gz|*.tgz) vdkv_gzip -t "$_ta_file" >/dev/null 2>&1 ;;
    *.tar) return 0 ;;
    *) return 1 ;;
  esac
}

# Inspect tar entries for ZipSlip/TarSlip traversal AND detect optional package prefix
_vdkv_safe_extract_tar() {
  _se_arch="$1"
  _se_dest="$2"
  _se_pkg="${3:-}"
  _se_skip_lib="${4:-0}"

  [ -f "$_se_arch" ] || return 1
  mkdir -p "$_se_dest" || return 1

  _vdkv_test_archive_stream "$_se_arch" || return 1

  _se_td=$(vdkv_mktemp_dir "vdkv_sextr") || return 1
  _se_dec_err="$_se_td/dec_err"
  rm -f "$_se_dec_err"
  _lst=$({ _vdkv_cat_archive_tar "$_se_arch" 2>/dev/null || : > "$_se_dec_err"; } | vdkv_tar -tf - 2>/dev/null)
  _se_rc=$?
  if [ "$_se_rc" -ne 0 ] || [ -f "$_se_dec_err" ]; then
    rm -rf "$_se_td"
    return 1
  fi

  # Reject any entry with leading '/' or '..' path traversal component
  if printf '%s\n' "$_lst" | awk '
    {
      p = $0
      gsub(/\r/, "", p)
      if (p ~ /^\// || p == ".." || p ~ /^\.\.\// || p ~ /\/\.\.\// || p ~ /\/\.\.$/) {
        bad = 1; exit
      }
    }
    END { exit bad ? 0 : 1 }
  '; then
    rm -rf "$_se_td"
    return 2
  fi

  # Detect if archive wraps everything in "<pkg>/..." (common in some legacy backups)
  _strip_n=0
  if [ -n "$_se_pkg" ]; then
    _all_prefixed=$(printf '%s\n' "$_lst" | awk -v p="$_se_pkg" '
      NF > 0 {
        ln = $0; gsub(/\r/, "", ln); sub(/^\.\//, "", ln)
        if (ln == "" || ln == ".") next
        seen++
        if (ln == p || ln == p "/" || substr(ln, 1, length(p) + 1) == p "/") matched++
      }
      END { print (seen > 0 && seen == matched) ? 1 : 0 }
    ')
    [ "$_all_prefixed" = "1" ] && _strip_n=1
  fi

  rm -f "$_se_dec_err"
  if [ "$_se_skip_lib" = "1" ]; then
    if [ "$_strip_n" -gt 0 ]; then
      { _vdkv_cat_archive_tar "$_se_arch" 2>/dev/null || : > "$_se_dec_err"; } | vdkv_tar -xf - -C "$_se_dest" --strip-components="$_strip_n" --exclude=lib --exclude=./lib 2>/dev/null || \
        { rm -f "$_se_dec_err"; { _vdkv_cat_archive_tar "$_se_arch" 2>/dev/null || : > "$_se_dec_err"; } | vdkv_tar -xf - -C "$_se_dest" --strip-components="$_strip_n" 2>/dev/null; }
    else
      { _vdkv_cat_archive_tar "$_se_arch" 2>/dev/null || : > "$_se_dec_err"; } | vdkv_tar -xf - -C "$_se_dest" --exclude=lib --exclude=./lib 2>/dev/null || \
        { rm -f "$_se_dec_err"; { _vdkv_cat_archive_tar "$_se_arch" 2>/dev/null || : > "$_se_dec_err"; } | vdkv_tar -xf - -C "$_se_dest" 2>/dev/null; }
    fi
  else
    if [ "$_strip_n" -gt 0 ]; then
      { _vdkv_cat_archive_tar "$_se_arch" 2>/dev/null || : > "$_se_dec_err"; } | vdkv_tar -xf - -C "$_se_dest" --strip-components="$_strip_n" 2>/dev/null
    else
      { _vdkv_cat_archive_tar "$_se_arch" 2>/dev/null || : > "$_se_dec_err"; } | vdkv_tar -xf - -C "$_se_dest" 2>/dev/null
    fi
  fi
  _ex_rc=$?
  _had_dec_err=0
  [ -f "$_se_dec_err" ] && _had_dec_err=1
  rm -rf "$_se_td"
  [ "$_ex_rc" -eq 0 ] && [ "$_had_dec_err" -eq 0 ]
}

# --- Find latest VD-KeyVault snapshot for a package ---------------------------
_vdkv_find_latest_snap() {
  _fl_pkgdir="$1"
  _best=""
  [ -d "$_fl_pkgdir" ] || return 1
  for _sd in "$_fl_pkgdir"/*; do
    [ -d "$_sd" ] || continue
    _sid="${_sd##*/}"
    vdkv_validate_snap_id "$_sid" || continue
    [ -f "$_sd/manifest.json" ] || continue
    if [ -z "$_best" ] || [ "$_sid" \> "$_best" ]; then
      _best="$_sid"
    fi
  done
  [ -n "$_best" ] || return 1
  printf '%s\n' "$_best"
  return 0
}

# --- Prune old VD-KeyVault snapshots when keep_snapshots > 0 ------------------
_vdkv_prune_snapshots() {
  _pr_pkgdir="$1"
  _pr_keep="$2"
  vdkv_validate_uint "$_pr_keep" || return 0
  [ "$_pr_keep" -gt 0 ] || return 0
  [ -d "$_pr_pkgdir" ] || return 0

  _list=""
  for _sd in "$_pr_pkgdir"/*; do
    [ -d "$_sd" ] || continue
    [ -L "$_sd" ] && continue
    _sid="${_sd##*/}"
    vdkv_validate_snap_id "$_sid" || continue
    [ -f "$_sd/manifest.json" ] || continue
    _list="${_list}${_list:+
}${_sid}"
  done
  [ -n "$_list" ] || return 0

  _idx=0
  printf '%s\n' "$_list" | LC_ALL=C sort -r | while IFS= read -r _sid; do
    [ -n "$_sid" ] || continue
    _idx=$((_idx + 1))
    if [ "$_idx" -gt "$_pr_keep" ]; then
      rm -rf "$_pr_pkgdir/$_sid" 2>/dev/null || true
    fi
  done
}

# --- backup_app <pkg> [options] -----------------------------------------------
backup_app() {
  _pkg=""
  _req_root=""
  _mode="new_snapshot"
  _label=""
  _opt_apk="1"
  _opt_data="1"
  _opt_ext="0"
  _opt_de="1"
  _opt_ks="1"
  _opt_acc="1"
  _opt_ssaid="1"
  _comp=""
  _keep="0"
  _log_file=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --root|--backup-root) shift; _req_root="${1:-}" ;;
      --mode)               shift; _mode="${1:-new_snapshot}" ;;
      --label)              shift; _label="${1:-}" ;;
      --apk)                shift; _opt_apk=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --apk"; return 1; } ;;
      --data)               shift; _opt_data=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --data"; return 1; } ;;
      --ext)                shift; _opt_ext=$(vdkv_norm_bool01 "${1:-0}") || { vdkv_json_error "invalid_flag" "Invalid --ext"; return 1; } ;;
      --de)                 shift; _opt_de=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --de"; return 1; } ;;
      --keystore)           shift; _opt_ks=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --keystore"; return 1; } ;;
      --accounts)           shift; _opt_acc=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --accounts"; return 1; } ;;
      --ssaid)              shift; _opt_ssaid=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --ssaid"; return 1; } ;;
      --compression)        shift; _comp="${1:-}" ;;
      --keep-snapshots)     shift; _keep="${1:-0}" ;;
      --log-file)           shift; _log_file="${1:-}" ;;
      -*)
        vdkv_json_error "unknown_option" "Unknown backup-app option: $1"
        return 1
        ;;
      *)
        if [ -z "$_pkg" ]; then
          _pkg="$1"
        else
          vdkv_json_error "unexpected_argument" "Unexpected argument: $1"
          return 1
        fi
        ;;
    esac
    shift
  done

  if ! vdkv_validate_pkg "$_pkg"; then
    vdkv_json_error "invalid_package" "Invalid Android package name: $_pkg"
    return 1
  fi

  case "$_mode" in
    new_snapshot|overwrite_latest) ;;
    *)
      vdkv_json_error "invalid_mode" "Mode must be new_snapshot or overwrite_latest"
      return 1
      ;;
  esac

  if [ -z "$_req_root" ]; then
    _req_root=$(storage_get_backup_root)
  fi
  _lroot=$(storage_sanitize_path "$_req_root") || {
    vdkv_json_error "invalid_path" "Invalid or unsafe backup root"
    return 1
  }

  if [ -z "$_comp" ]; then
    _comp=$(storage_get_compression)
  fi
  case "$_comp" in
    zstd|gzip|none) ;;
    *)
      vdkv_json_error "invalid_compression" "Compression must be zstd, gzip, or none"
      return 1
      ;;
  esac
  if [ "$_comp" = "zstd" ] && ! vdkv_has_zstd; then
    vdkv_log_msg "$_log_file" "WARN: zstd binary unavailable on host, falling back to gzip"
    _comp="gzip"
  fi

  vdkv_validate_uint "$_keep" || _keep=0
  _clean_label=""
  [ -n "$_label" ] && _clean_label=$(vdkv_sanitize_label "$_label")

  _ext_suffix=".tar"
  case "$_comp" in
    zstd) _ext_suffix=".tar.zst" ;;
    gzip) _ext_suffix=".tar.gz" ;;
    none) _ext_suffix=".tar" ;;
  esac

  # Prepare target package directory (use logical path for writes so FUSE sets media_rw)
  _pkg_dir="$_lroot/$_pkg"
  mkdir -p "$_pkg_dir" 2>/dev/null || {
    vdkv_json_error "mkdir_failed" "Unable to create backup directory: $_pkg_dir"
    return 1
  }

  _uid=$(vdkv_resolve_pkg_uid "$_pkg" 2>/dev/null || echo "0")
  vdkv_validate_uint "$_uid" || _uid=0
  _ver_pair=$(vdkv_get_pkg_version "$_pkg" 2>/dev/null || printf '\t0')
  _ver_name="${_ver_pair%%	*}"
  _ver_code="${_ver_pair#*	}"
  vdkv_validate_uint "$_ver_code" || _ver_code=0

  _now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "1970-01-01T00:00:00Z")
  _now_id=$(date +%Y-%m-%d_%H-%M-%S 2>/dev/null || echo "snapshot")

  # Decide snapshot ID (NEVER overwrite existing snapshots in new_snapshot mode!)
  _target_sid=""
  _replacing_existing=0
  if [ "$_mode" = "overwrite_latest" ]; then
    _latest_sid=$(_vdkv_find_latest_snap "$_pkg_dir" 2>/dev/null || true)
    if [ -n "$_latest_sid" ]; then
      _target_sid="$_latest_sid"
      _replacing_existing=1
    fi
  fi
  if [ -z "$_target_sid" ]; then
    _base_sid="$_now_id"
    [ -n "$_clean_label" ] && _base_sid="${_now_id}_${_clean_label}"
    _target_sid="$_base_sid"
    _n_col=2
    while [ -e "$_pkg_dir/$_target_sid" ]; do
      _target_sid="${_base_sid}_${_n_col}"
      _n_col=$((_n_col + 1))
    done
  fi

  _work_dir="$_pkg_dir/.inprogress_$$"
  rm -rf "$_work_dir" 2>/dev/null || true
  mkdir -p "$_work_dir" || {
    vdkv_json_error "mkdir_failed" "Unable to create staging snapshot dir"
    return 1
  }

  vdkv_log_msg "$_log_file" "Backup $_pkg -> $_target_sid (mode=$_mode, comp=$_comp)"

  _parts_list=""
  _split_count=0

  # 1. APK backup (supports Split APKs: base.apk + split_*.apk)
  if [ "$_opt_apk" = "1" ]; then
    _apk_paths=$(vdkv_pm path "$_pkg" 2>/dev/null | sed -n 's/^package://p' | tr -d '\r')
    if [ -n "$_apk_paths" ]; then
      mkdir -p "$_work_dir/apk"
      _copied_apk=0
      _apk_idx=0
      _apk_err=0
      # Use temp file so subshell counters persist
      printf '%s\n' "$_apk_paths" > "$_work_dir/.apks.tmp"
      while IFS= read -r _ap; do
        [ -n "$_ap" ] || continue
        if [ ! -f "$_ap" ]; then
          vdkv_log_msg "$_log_file" "WARN: APK path missing: $_ap"
          continue
        fi
        _aname="${_ap##*/}"
        case "$_aname" in
          *.apk) ;;
          *) _aname="split_${_apk_idx}.apk" ;;
        esac
        if [ -e "$_work_dir/apk/$_aname" ]; then
          _aname="split_${_apk_idx}_${_aname}"
        fi
        if cp "$_ap" "$_work_dir/apk/$_aname" 2>/dev/null; then
          _copied_apk=$((_copied_apk + 1))
          [ "$_aname" != "base.apk" ] && _split_count=$((_split_count + 1))
        else
          _apk_err=1
        fi
        _apk_idx=$((_apk_idx + 1))
      done < "$_work_dir/.apks.tmp"
      rm -f "$_work_dir/.apks.tmp"
      if [ "$_apk_err" = "1" ]; then
        rm -rf "$_work_dir"
        vdkv_json_error "apk_copy_failed" "Failed copying APK files for $_pkg"
        return 1
      fi
      if [ "$_copied_apk" -gt 0 ]; then
        _parts_list="${_parts_list} apk"
        vdkv_log_msg "$_log_file" "  APK: $_copied_apk file(s) (splits=$_split_count)"
      fi
    else
      vdkv_log_msg "$_log_file" "  APK: skipped (no APK paths returned by pm path)"
    fi
  fi

  # 2. App Data (/data/user/0/<pkg>, preserves no_backup/, excludes cache, code_cache, lib)
  if [ "$_opt_data" = "1" ]; then
    _data_src="$VDKV_DATA_CE_ROOT/$_pkg"
    if [ -d "$_data_src" ]; then
      _vdkv_archive_dir "$_data_src" "$_work_dir/data${_ext_suffix}" "$_comp" 1
      _arc_rc=$?
      if [ "$_arc_rc" -eq 0 ]; then
        _parts_list="${_parts_list} data"
        vdkv_log_msg "$_log_file" "  Data: archived data${_ext_suffix}"
      elif [ "$_arc_rc" -eq 2 ]; then
        vdkv_log_msg "$_log_file" "  Data: empty (only cache/lib present)"
      else
        rm -rf "$_work_dir"
        vdkv_json_error "data_backup_failed" "Failed archiving app data for $_pkg"
        return 1
      fi
    else
      vdkv_log_msg "$_log_file" "  Data: directory not found ($_data_src)"
    fi
  fi

  # 3. Device-Protected Data (/data/user_de/0/<pkg>)
  if [ "$_opt_de" = "1" ]; then
    _de_src="$VDKV_DATA_DE_ROOT/$_pkg"
    if [ -d "$_de_src" ]; then
      _vdkv_archive_dir "$_de_src" "$_work_dir/de${_ext_suffix}" "$_comp" 0
      _de_rc=$?
      if [ "$_de_rc" -eq 0 ]; then
        _parts_list="${_parts_list} de"
        vdkv_log_msg "$_log_file" "  DE Data: archived de${_ext_suffix}"
      elif [ "$_de_rc" -eq 1 ]; then
        rm -rf "$_work_dir"
        vdkv_json_error "de_backup_failed" "Failed archiving device-protected data for $_pkg"
        return 1
      fi
    fi
  fi

  # 4. External Data (/sdcard/Android/data/<pkg>) & OBB (/sdcard/Android/obb/<pkg>)
  if [ "$_opt_ext" = "1" ]; then
    _ext_any=0
    _ext_dsrc="$VDKV_EXT_DATA_ROOT/$_pkg"
    if [ -d "$_ext_dsrc" ]; then
      _vdkv_archive_dir "$_ext_dsrc" "$_work_dir/ext_data${_ext_suffix}" "$_comp" 0
      [ $? -eq 0 ] && _ext_any=1
    fi
    _ext_osrc="$VDKV_EXT_OBB_ROOT/$_pkg"
    if [ -d "$_ext_osrc" ]; then
      _vdkv_archive_dir "$_ext_osrc" "$_work_dir/ext_obb${_ext_suffix}" "$_comp" 0
      [ $? -eq 0 ] && _ext_any=1
    fi
    if [ "$_ext_any" = "1" ]; then
      _parts_list="${_parts_list} ext"
      vdkv_log_msg "$_log_file" "  External/OBB: archived"
    fi
  fi

  # 5. KeyVault Delegation (keystore, accounts, ssaid -> common/vdkv-keyvault.sh)
  if [ "$_opt_ks" = "1" ] || [ "$_opt_acc" = "1" ] || [ "$_opt_ssaid" = "1" ]; then
    _kv_script="$VDKV_MODDIR/common/vdkv-keyvault.sh"
    if [ -f "$_kv_script" ]; then
      _kv_out=$(sh "$_kv_script" backup-app "$_pkg" "$_work_dir" "$_lroot" \
        --keystore "$_opt_ks" --accounts "$_opt_acc" --ssaid "$_opt_ssaid" 2>&1) || true
      vdkv_log_msg "$_log_file" "  KeyVault: $_kv_out"
      if [ "$_opt_ks" = "1" ] && { [ -f "$_work_dir/keystore_rows.sqlite" ] || [ -f "$_work_dir/omk_meta.json" ]; }; then
        _parts_list="${_parts_list} keystore"
      fi
      if [ "$_opt_acc" = "1" ] && { [ -f "$_work_dir/accounts.sql" ] || [ -f "$_work_dir/accounts_meta.json" ]; }; then
        _parts_list="${_parts_list} accounts"
      fi
      if [ "$_opt_ssaid" = "1" ] && [ -f "$_work_dir/ssaid.json" ]; then
        _parts_list="${_parts_list} ssaid"
      fi
    else
      vdkv_log_msg "$_log_file" "  KeyVault: common/vdkv-keyvault.sh not present, skipped"
    fi
  fi

  # 6. Compute per-file SHA-256 checksums, sizes, and write complete manifest.json
  _files_tsv="$_work_dir/.files.tsv"
  : > "$_files_tsv"
  for _f in "$_work_dir"/apk/* "$_work_dir"/*; do
    [ -f "$_f" ] || continue
    _rel="${_f#$_work_dir/}"
    case "$_rel" in
      .*|manifest.json) continue ;;
    esac
    _fsize=$(vdkv_file_size "$_f")
    _fsha=$(vdkv_sha256_file "$_f" 2>/dev/null || echo "")
    printf '%s\t%s\t%s\n' "$_rel" "$_fsize" "$_fsha" >> "$_files_tsv"
  done

  _total_bytes=$(awk -F'\t' '{ if ($2 ~ /^[0-9]+$/) s += $2 } END { printf "%.0f\n", s + 0 }' "$_files_tsv")
  _parts_json=$(printf '%s\n' $_parts_list | awk '
    NF > 0 && !($0 in seen) { seen[$0]=1; arr[++n]=$0 }
    END {
      printf "["
      for (i=1; i<=n; i++) printf "%s\"%s\"", (i>1?",":""), arr[i]
      printf "]"
    }
  ')
  _files_json=$(LC_ALL=C sort "$_files_tsv" 2>/dev/null | awk -F'\t' '
    function jesc(s) { gsub(/\\/,"\\\\",s); gsub(/"/,"\\\"",s); return s }
    BEGIN { printf "[" }
    NF >= 3 {
      if (n > 0) printf ","
      printf "{\"path\":\"%s\",\"size\":%s,\"sha256\":\"%s\"}", jesc($1), ($2 ~ /^[0-9]+$/ ? $2 : 0), jesc($3)
      n++
    }
    END { printf "]" }
  ')
  rm -f "$_files_tsv"

  _app_lbl=$(printf '%s\n' "$_pkg" | awk '
    {
      n = split($0, a, ".")
      s = a[n]
      if ((s=="android"||s=="app"||s=="mobile") && n>=2) s = a[n-1]
      print toupper(substr(s,1,1)) substr(s,2)
    }
  ')

  cat > "$_work_dir/manifest.json.tmp" <<EOF
{
  "schema_version": 1,
  "format": "vdkv",
  "package": "$(vdkv_json_escape "$_pkg")",
  "app_label": "$(vdkv_json_escape "$_app_lbl")",
  "snapshot_id": "$(vdkv_json_escape "$_target_sid")",
  "label": "$(vdkv_json_escape "$_clean_label")",
  "timestamp": "$(vdkv_json_escape "$_now_iso")",
  "mode": "$(vdkv_json_escape "$_mode")",
  "version_name": "$(vdkv_json_escape "$_ver_name")",
  "version_code": $_ver_code,
  "old_uid": $_uid,
  "compression": "$(vdkv_json_escape "$_comp")",
  "split_count": $_split_count,
  "size_bytes": $_total_bytes,
  "parts": $_parts_json,
  "files": $_files_json
}
EOF
  mv -f "$_work_dir/manifest.json.tmp" "$_work_dir/manifest.json" || {
    rm -rf "$_work_dir"
    vdkv_json_error "manifest_write_failed" "Unable to write manifest.json"
    return 1
  }

  # 7. Atomically commit snapshot directory
  _final_dir="$_pkg_dir/$_target_sid"
  if [ "$_replacing_existing" = "1" ] && [ -d "$_final_dir" ]; then
    _old_tmp="$_pkg_dir/.old_$$"
    rm -rf "$_old_tmp" 2>/dev/null || true
    mv "$_final_dir" "$_old_tmp" || {
      rm -rf "$_work_dir"
      vdkv_json_error "commit_failed" "Unable to swap existing snapshot"
      return 1
    }
    if mv "$_work_dir" "$_final_dir"; then
      rm -rf "$_old_tmp" 2>/dev/null || true
    else
      mv "$_old_tmp" "$_final_dir" 2>/dev/null || true
      rm -rf "$_work_dir"
      vdkv_json_error "commit_failed" "Unable to move new snapshot into place"
      return 1
    fi
  else
    mv "$_work_dir" "$_final_dir" || {
      rm -rf "$_work_dir"
      vdkv_json_error "commit_failed" "Unable to finalize snapshot directory"
      return 1
    }
  fi

  # Optional retention pruning (only when explicitly requested > 0)
  if [ "$_keep" -gt 0 ]; then
    _vdkv_prune_snapshots "$_pkg_dir" "$_keep"
  fi

  vdkv_log_msg "$_log_file" "Backup complete: $_pkg/$_target_sid (${_total_bytes} bytes)"

  printf '{"ok":true,"package":"%s","snapshot_id":"%s","format":"vdkv","mode":"%s","label":"%s","timestamp":"%s","old_uid":%s,"version_name":"%s","version_code":%s,"compression":"%s","split_count":%d,"size_bytes":%s,"parts":%s,"path":"%s"}\n' \
    "$(vdkv_json_escape "$_pkg")" "$(vdkv_json_escape "$_target_sid")" \
    "$(vdkv_json_escape "$_mode")" "$(vdkv_json_escape "$_clean_label")" \
    "$(vdkv_json_escape "$_now_iso")" "$_uid" \
    "$(vdkv_json_escape "$_ver_name")" "$_ver_code" \
    "$(vdkv_json_escape "$_comp")" "$_split_count" "$_total_bytes" \
    "$_parts_json" "$(vdkv_json_escape "$_final_dir")"
  return 0
}

# --- Verify manifest.json SHA-256 entries -------------------------------------
_vdkv_verify_manifest() {
  _vm_dir="$1"
  _vm_man="$_vm_dir/manifest.json"
  [ -f "$_vm_man" ] || return 0

  # Detect truncated/malformed manifest.json instead of silently returning 0
  if ! awk '
    { buf = buf $0 }
    END {
      gsub(/[ \t\r\n]+/, "", buf)
      exit (substr(buf, 1, 1) == "{" && substr(buf, length(buf), 1) == "}") ? 0 : 1
    }
  ' "$_vm_man"; then
    printf 'manifest.json\n'
    return 1
  fi

  _vm_pairs=$(awk '
    {
      buf = buf $0 "\n"
    }
    END {
      rest = buf
      if (!match(rest, /"files"[ \t\r\n]*:[ \t\r\n]*\[/)) exit 0
      rest = substr(rest, RSTART + RLENGTH)
      if (match(rest, /\]/)) {
        rest = substr(rest, 1, RSTART - 1)
      }
      while (match(rest, /\{[^}]*\}/)) {
        obj = substr(rest, RSTART, RLENGTH)
        rest = substr(rest, RSTART + RLENGTH)
        p = ""; h = ""
        if (match(obj, /"path"[ \t\r\n]*:[ \t\r\n]*"[^"]*"/)) {
          p = substr(obj, RSTART, RLENGTH)
          sub(/^[^:]*:[ \t\r\n]*"/, "", p); sub(/"$/, "", p)
        }
        if (match(obj, /"sha256"[ \t\r\n]*:[ \t\r\n]*"[^"]*"/)) {
          h = substr(obj, RSTART, RLENGTH)
          sub(/^[^:]*:[ \t\r\n]*"/, "", h); sub(/"$/, "", h)
        }
        if (p != "") print p "\t" tolower(h)
      }
    }
  ' "$_vm_man")

  [ -n "$_vm_pairs" ] || return 0
  _vm_td=$(vdkv_mktemp_dir "vdkv_verify") || return 1
  _vm_tmp="$_vm_td/pairs.tsv"
  printf '%s\n' "$_vm_pairs" > "$_vm_tmp"
  _vm_bad=""
  while IFS='	' read -r _vp _vh; do
    [ -n "$_vp" ] || continue
    case "$_vp" in
      /*|*..*|*\\*) _vm_bad="$_vp"; break ;;
    esac
    case "$_vh" in
      ""|*[!0123456789abcdef]*)
        _vm_bad="$_vp"
        break
        ;;
    esac
    if [ "${#_vh}" -ne 64 ]; then
      _vm_bad="$_vp"
      break
    fi
    if [ ! -f "$_vm_dir/$_vp" ]; then
      _vm_bad="$_vp"
      break
    fi
    _got=$(vdkv_sha256_file "$_vm_dir/$_vp" 2>/dev/null || echo "")
    if [ "$_got" != "$_vh" ]; then
      _vm_bad="$_vp"
      break
    fi
  done < "$_vm_tmp"
  rm -rf "$_vm_td"

  if [ -n "$_vm_bad" ]; then
    printf '%s\n' "$_vm_bad"
    return 1
  fi
  return 0
}

# --- Split APK Staged Session Installer (Android 12-17, NEVER install-multiple)
_vdkv_install_apks_session() {
  _ia_dir="$1"
  _ia_log="$2"

  _ia_td=$(vdkv_mktemp_dir "vdkv_inst") || return 1
  _ia_list="$_ia_td/apks.txt"
  : > "$_ia_list"

  # Prefer apk/ subdir (VD-KeyVault), fall back to top-level *.apk (Neo Backup)
  _base=""
  if [ -d "$_ia_dir/apk" ]; then
    [ -f "$_ia_dir/apk/base.apk" ] && _base="$_ia_dir/apk/base.apk"
    [ -n "$_base" ] && printf '%s\n' "$_base" >> "$_ia_list"
    for _a in "$_ia_dir"/apk/*.apk; do
      [ -f "$_a" ] || continue
      [ "$_a" = "$_base" ] && continue
      printf '%s\n' "$_a" >> "$_ia_list"
    done
  fi
  if [ ! -s "$_ia_list" ]; then
    [ -f "$_ia_dir/base.apk" ] && _base="$_ia_dir/base.apk"
    [ -n "$_base" ] && printf '%s\n' "$_base" >> "$_ia_list"
    for _a in "$_ia_dir"/*.apk; do
      [ -f "$_a" ] || continue
      [ "$_a" = "$_base" ] && continue
      printf '%s\n' "$_a" >> "$_ia_list"
    done
  fi

  if [ ! -s "$_ia_list" ]; then
    rm -rf "$_ia_td"
    return 2
  fi

  # Compute exact total bytes via 64-bit awk (avoids mksh 32-bit overflow)
  _total_apk_bytes=$(
    while IFS= read -r _af; do
      vdkv_file_size "$_af"
    done < "$_ia_list" | awk '{ if ($1 ~ /^[0-9]+$/) s += $1 } END { printf "%.0f\n", s + 0 }'
  )

  vdkv_log_msg "$_ia_log" "  APK install session: total ${_total_apk_bytes} bytes"
  _create_out=$(vdkv_pm install-create -r -S "$_total_apk_bytes" 2>&1) || {
    rm -rf "$_ia_td"
    vdkv_log_msg "$_ia_log" "  ERROR: pm install-create failed: $_create_out"
    return 1
  }
  _sess_id=$(printf '%s\n' "$_create_out" | sed -n 's/.*\[\([0-9][0-9]*\)\].*/\1/p' | head -n 1)
  if ! vdkv_validate_uint "$_sess_id"; then
    rm -rf "$_ia_td"
    vdkv_log_msg "$_ia_log" "  ERROR: unable to parse install session ID from: $_create_out"
    return 1
  fi

  _write_failed=0
  _idx=0
  while IFS= read -r _af; do
    [ -n "$_af" ] || continue
    _aname="${_af##*/}"
    _asize=$(vdkv_file_size "$_af")
    # Stream APK via stdin ('-') so system_server never hits FUSE/SELinux read errors
    _wout=$(vdkv_pm install-write -S "$_asize" "$_sess_id" "$_aname" - < "$_af" 2>&1) || {
      vdkv_log_msg "$_ia_log" "  ERROR: pm install-write failed on $_aname: $_wout"
      _write_failed=1
      break
    }
    _idx=$((_idx + 1))
  done < "$_ia_list"
  rm -rf "$_ia_td"

  if [ "$_write_failed" = "1" ]; then
    vdkv_pm install-abandon "$_sess_id" >/dev/null 2>&1 || true
    return 1
  fi

  _commit_out=$(vdkv_pm install-commit "$_sess_id" 2>&1) || {
    vdkv_log_msg "$_ia_log" "  ERROR: pm install-commit failed: $_commit_out"
    vdkv_pm install-abandon "$_sess_id" >/dev/null 2>&1 || true
    return 1
  }
  vdkv_log_msg "$_ia_log" "  APK install committed (session $_sess_id, $_idx file(s))"
  return 0
}

# --- restore_app <pkg> <snap_id> [options] ------------------------------------
restore_app() {
  _pkg=""
  _snap_id=""
  _req_root=""
  _opt_apk="1"
  _opt_data="1"
  _opt_ext="1"
  _opt_de="1"
  _opt_ks="1"
  _opt_acc="1"
  _opt_ssaid="1"
  _opt_verify="1"
  _log_file=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --root|--backup-root) shift; _req_root="${1:-}" ;;
      --apk)                shift; _opt_apk=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --apk"; return 1; } ;;
      --data)               shift; _opt_data=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --data"; return 1; } ;;
      --ext)                shift; _opt_ext=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --ext"; return 1; } ;;
      --de)                 shift; _opt_de=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --de"; return 1; } ;;
      --keystore)           shift; _opt_ks=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --keystore"; return 1; } ;;
      --accounts)           shift; _opt_acc=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --accounts"; return 1; } ;;
      --ssaid)              shift; _opt_ssaid=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --ssaid"; return 1; } ;;
      --verify)             shift; _opt_verify=$(vdkv_norm_bool01 "${1:-1}") || { vdkv_json_error "invalid_flag" "Invalid --verify"; return 1; } ;;
      --log-file)           shift; _log_file="${1:-}" ;;
      -*)
        vdkv_json_error "unknown_option" "Unknown restore-app option: $1"
        return 1
        ;;
      *)
        if [ -z "$_pkg" ]; then _pkg="$1"
        elif [ -z "$_snap_id" ]; then _snap_id="$1"
        else
          vdkv_json_error "unexpected_argument" "Unexpected argument: $1"
          return 1
        fi
        ;;
    esac
    shift
  done

  if ! vdkv_validate_pkg "$_pkg"; then
    vdkv_json_error "invalid_package" "Invalid Android package name"
    return 1
  fi
  if ! vdkv_validate_snap_id "$_snap_id"; then
    vdkv_json_error "invalid_snapshot_id" "Invalid or unsafe snapshot ID"
    return 1
  fi
  if [ -z "$_req_root" ]; then
    _req_root=$(storage_get_backup_root)
  fi
  _lroot=$(storage_sanitize_path "$_req_root") || {
    vdkv_json_error "invalid_path" "Invalid or unsafe backup root"
    return 1
  }
  _proot=$(storage_to_phys_path "$_lroot")
  _snap_dir="$_proot/$_pkg/$_snap_id"

  if [ ! -d "$_snap_dir" ] || [ -L "$_snap_dir" ]; then
    vdkv_json_error "snapshot_not_found" "Snapshot does not exist: $_lroot/$_pkg/$_snap_id"
    return 1
  fi

  _fmt="neobackup"
  _old_uid="0"
  if [ -f "$_snap_dir/manifest.json" ]; then
    _fmt="vdkv"
    _old_uid=$(awk '
      /"old_uid"[ \t\r\n]*:[ \t\r\n]*[0-9]+/ {
        if (match($0, /"old_uid"[ \t\r\n]*:[ \t\r\n]*[0-9]+/)) {
          s = substr($0, RSTART, RLENGTH); sub(/^[^:]*:[ \t\r\n]*/, "", s); print s; exit
        }
      }
    ' "$_snap_dir/manifest.json" 2>/dev/null)
    vdkv_validate_uint "$_old_uid" || _old_uid=0

    # Verify manifest SHA-256 checksums before restoring
    if [ "$_opt_verify" = "1" ]; then
      _bad_file=$(_vdkv_verify_manifest "$_snap_dir")
      if [ $? -ne 0 ]; then
        vdkv_log_msg "$_log_file" "ERROR: SHA-256 checksum mismatch on $_bad_file"
        printf '{"ok":false,"error":"checksum_mismatch","file":"%s","message":"Manifest integrity check failed"}\n' \
          "$(vdkv_json_escape "$_bad_file")"
        return 1
      fi
    fi
  fi

  vdkv_log_msg "$_log_file" "Restore $_pkg/$_snap_id (format=$_fmt)"
  _restored=""
  _needs_reboot="false"

  # 1. APK / Split APK install via staged session API
  if [ "$_opt_apk" = "1" ]; then
    _vdkv_install_apks_session "$_snap_dir" "$_log_file"
    _ia_rc=$?
    if [ "$_ia_rc" -eq 0 ]; then
      _restored="${_restored} apk"
    elif [ "$_ia_rc" -eq 1 ]; then
      vdkv_json_error "apk_install_failed" "Failed installing APK(s) for $_pkg"
      return 1
    fi
  fi

  # 2. Resolve installed UID after APK install
  _new_uid=$(vdkv_resolve_pkg_uid "$_pkg" 2>/dev/null || echo "")
  if ! vdkv_validate_uint "$_new_uid"; then
    if [ "$_opt_data" = "1" ] || [ "$_opt_de" = "1" ] || [ "$_opt_ks" = "1" ] || [ "$_opt_acc" = "1" ] || [ "$_opt_ssaid" = "1" ]; then
      vdkv_json_error "package_not_installed" "Package $_pkg is not installed (cannot resolve UID)"
      return 1
    fi
    _new_uid=0
  fi

  # Single-app quiesce before touching app data (appId >= 10000 only)
  if [ "$_new_uid" -ge 10000 ] 2>/dev/null; then
    vdkv_am force-stop "$_pkg" >/dev/null 2>&1 || true
  fi

  # 3. Restore App Data (supports both vdkv & neobackup data.tar.{zst,gz} / data.tar)
  if [ "$_opt_data" = "1" ]; then
    _d_arch=""
    for _cand in "$_snap_dir/data.tar.zst" "$_snap_dir/data.tar.gz" "$_snap_dir/data.tar"; do
      if [ -f "$_cand" ]; then _d_arch="$_cand"; break; fi
    done
    if [ -n "$_d_arch" ]; then
      _data_dst="$VDKV_DATA_CE_ROOT/$_pkg"
      mkdir -p "$_data_dst" || { vdkv_json_error "data_restore_failed" "Cannot create $_data_dst"; return 1; }

      # Preserve lib symlink!
      _lib_target=""
      if [ -L "$_data_dst/lib" ]; then
        _lib_target=$(readlink "$_data_dst/lib" 2>/dev/null || true)
      fi

      # Clear stale files inside app data dir EXCEPT lib symlink
      for _old in "$_data_dst"/* "$_data_dst"/.[!.]* "$_data_dst"/..?*; do
        [ -e "$_old" ] || [ -L "$_old" ] || continue
        case "${_old##*/}" in
          .|..|lib) continue ;;
        esac
        rm -rf "$_old" 2>/dev/null || true
      done

      _vdkv_safe_extract_tar "$_d_arch" "$_data_dst" "$_pkg" 1
      _ex_rc=$?
      if [ "$_ex_rc" -eq 2 ]; then
        vdkv_json_error "unsafe_archive" "Rejected archive with path traversal entry"
        return 1
      elif [ "$_ex_rc" -ne 0 ]; then
        vdkv_json_error "data_restore_failed" "Failed extracting $_d_arch"
        return 1
      fi

      # Ensure preserved lib symlink remains intact
      if [ -n "$_lib_target" ] && [ ! -L "$_data_dst/lib" ]; then
        rm -rf "$_data_dst/lib" 2>/dev/null || true
        ln -s "$_lib_target" "$_data_dst/lib" 2>/dev/null || true
      fi

      # Ownership & SELinux context (when running as root; never chown the lib symlink)
      if [ "$(id -u 2>/dev/null || echo 1)" = "0" ] && [ "$_new_uid" -gt 0 ]; then
        chown "$_new_uid:$_new_uid" "$_data_dst" 2>/dev/null || true
        for _item in "$_data_dst"/* "$_data_dst"/.[!.]* "$_data_dst"/..?*; do
          [ -e "$_item" ] || [ -L "$_item" ] || continue
          case "${_item##*/}" in
            .|..|lib) continue ;;
          esac
          chown -R "$_new_uid:$_new_uid" "$_item" 2>/dev/null || true
        done
      fi
      vdkv_restorecon "$_data_dst"
      _restored="${_restored} data"
      vdkv_log_msg "$_log_file" "  Data: restored from ${_d_arch##*/} (uid=$_new_uid)"
    fi
  fi

  # 4. Restore Device-Protected Data (vdkv de.tar.* OR neobackup device_protected_files.tar.*)
  if [ "$_opt_de" = "1" ]; then
    _de_arch=""
    for _cand in \
      "$_snap_dir/de.tar.zst" "$_snap_dir/de.tar.gz" "$_snap_dir/de.tar" \
      "$_snap_dir/device_protected_files.tar.zst" "$_snap_dir/device_protected_files.tar.gz" "$_snap_dir/device_protected_files.tar"; do
      if [ -f "$_cand" ]; then _de_arch="$_cand"; break; fi
    done
    if [ -n "$_de_arch" ]; then
      _de_dst="$VDKV_DATA_DE_ROOT/$_pkg"
      mkdir -p "$_de_dst" || { vdkv_json_error "de_restore_failed" "Cannot create $_de_dst"; return 1; }
      _vdkv_safe_extract_tar "$_de_arch" "$_de_dst" "$_pkg" 0
      _ex_rc=$?
      if [ "$_ex_rc" -eq 2 ]; then
        vdkv_json_error "unsafe_archive" "Rejected DE archive with path traversal entry"
        return 1
      elif [ "$_ex_rc" -ne 0 ]; then
        vdkv_json_error "de_restore_failed" "Failed extracting $_de_arch"
        return 1
      fi
      if [ "$(id -u 2>/dev/null || echo 1)" = "0" ] && [ "$_new_uid" -gt 0 ]; then
        chown -R "$_new_uid:$_new_uid" "$_de_dst" 2>/dev/null || true
      fi
      vdkv_restorecon "$_de_dst"
      _restored="${_restored} de"
      vdkv_log_msg "$_log_file" "  DE Data: restored from ${_de_arch##*/}"
    fi
  fi

  # 5. Restore External Data, OBB, Media (supports both vdkv & neobackup archive names)
  if [ "$_opt_ext" = "1" ]; then
    _ext_done=0
    for _cand in "$_snap_dir/ext_data.tar.zst" "$_snap_dir/ext_data.tar.gz" "$_snap_dir/ext_data.tar" \
                 "$_snap_dir/external_files.tar.zst" "$_snap_dir/external_files.tar.gz" "$_snap_dir/external_files.tar"; do
      if [ -f "$_cand" ]; then
        mkdir -p "$VDKV_EXT_DATA_ROOT/$_pkg" 2>/dev/null || true
        if _vdkv_safe_extract_tar "$_cand" "$VDKV_EXT_DATA_ROOT/$_pkg" "$_pkg" 0; then
          _ext_done=1
        fi
        break
      fi
    done
    for _cand in "$_snap_dir/ext_obb.tar.zst" "$_snap_dir/ext_obb.tar.gz" "$_snap_dir/ext_obb.tar" \
                 "$_snap_dir/obb_files.tar.zst" "$_snap_dir/obb_files.tar.gz" "$_snap_dir/obb_files.tar"; do
      if [ -f "$_cand" ]; then
        mkdir -p "$VDKV_EXT_OBB_ROOT/$_pkg" 2>/dev/null || true
        if _vdkv_safe_extract_tar "$_cand" "$VDKV_EXT_OBB_ROOT/$_pkg" "$_pkg" 0; then
          _ext_done=1
        fi
        break
      fi
    done
    for _cand in "$_snap_dir/media_files.tar.zst" "$_snap_dir/media_files.tar.gz" "$_snap_dir/media_files.tar"; do
      if [ -f "$_cand" ]; then
        mkdir -p "$VDKV_EXT_MEDIA_ROOT/$_pkg" 2>/dev/null || true
        if _vdkv_safe_extract_tar "$_cand" "$VDKV_EXT_MEDIA_ROOT/$_pkg" "$_pkg" 0; then
          _ext_done=1
        fi
        break
      fi
    done
    if [ "$_ext_done" = "1" ]; then
      _restored="${_restored} ext"
      vdkv_log_msg "$_log_file" "  External/OBB/Media: restored"
    fi
  fi

  # 6. Delegate Keystore / Accounts / SSAID to common/vdkv-keyvault.sh
  if [ "$_opt_ks" = "1" ] || [ "$_opt_acc" = "1" ] || [ "$_opt_ssaid" = "1" ]; then
    _has_kv_files=0
    [ -f "$_snap_dir/keystore_rows.sqlite" ] || [ -f "$_snap_dir/omk_meta.json" ] && _has_kv_files=1
    [ -f "$_snap_dir/accounts.sql" ] && _has_kv_files=1
    [ -f "$_snap_dir/ssaid.json" ] && _has_kv_files=1

    _kv_script="$VDKV_MODDIR/common/vdkv-keyvault.sh"
    if [ "$_has_kv_files" = "1" ] && [ -f "$_kv_script" ]; then
      _kv_res=$(sh "$_kv_script" restore-app "$_pkg" "$_snap_dir" "$_proot" \
        --keystore "$_opt_ks" --accounts "$_opt_acc" --ssaid "$_opt_ssaid" \
        --old-uid "$_old_uid" --new-uid "$_new_uid" 2>&1)
      _kv_rc=$?
      vdkv_log_msg "$_log_file" "  KeyVault restore (rc=$_kv_rc): $_kv_res"
      if [ "$_kv_rc" -ne 0 ]; then
        vdkv_json_error "keyvault_restore_failed" "KeyVault restore failed for $_pkg"
        return 1
      fi
      case "$_kv_res" in
        *'"needs_reboot":true'*) _needs_reboot="true" ;;
      esac
      [ -f "$VDKV_POST_FS_SCRIPT" ] && _needs_reboot="true"
      [ "$_opt_ks" = "1" ] && [ -f "$_snap_dir/keystore_rows.sqlite" ] && _restored="${_restored} keystore"
      [ "$_opt_acc" = "1" ] && [ -f "$_snap_dir/accounts.sql" ] && _restored="${_restored} accounts"
      [ "$_opt_ssaid" = "1" ] && [ -f "$_snap_dir/ssaid.json" ] && _restored="${_restored} ssaid"
    fi
  fi

  _restored_json=$(printf '%s\n' $_restored | awk '
    NF > 0 && !($0 in seen) { seen[$0]=1; arr[++n]=$0 }
    END {
      printf "["
      for (i=1; i<=n; i++) printf "%s\"%s\"", (i>1?",":""), arr[i]
      printf "]"
    }
  ')

  vdkv_log_msg "$_log_file" "Restore complete: $_pkg/$_snap_id (needs_reboot=$_needs_reboot)"

  printf '{"ok":true,"package":"%s","snapshot_id":"%s","format":"%s","new_uid":%s,"restored_parts":%s,"needs_reboot":%s}\n' \
    "$(vdkv_json_escape "$_pkg")" "$(vdkv_json_escape "$_snap_id")" \
    "$_fmt" "$_new_uid" "$_restored_json" "$_needs_reboot"
  return 0
}

# --- delete_snapshot <root> <pkg> <snap_id> -----------------------------------
# Strict path-traversal, symlink-escape, and non-snapshot protection!
delete_snapshot() {
  _req_root="${1:-}"
  _pkg="${2:-}"
  _snap_id="${3:-}"

  # Support 2-arg form (using default backup root) if only pkg + snap_id given
  if [ "$#" -eq 2 ]; then
    _pkg="$1"
    _snap_id="$2"
    _req_root=$(storage_get_backup_root)
  fi

  _lroot=$(storage_sanitize_path "$_req_root") || {
    vdkv_json_error "invalid_path" "Invalid or unsafe backup root path"
    return 1
  }
  if ! vdkv_validate_pkg "$_pkg"; then
    vdkv_json_error "invalid_package" "Invalid Android package name"
    return 1
  fi
  if ! vdkv_validate_snap_id "$_snap_id"; then
    vdkv_json_error "invalid_snapshot_id" "Invalid or unsafe snapshot ID"
    return 1
  fi

  _pkg_dir="$_lroot/$_pkg"
  _snap_dir="$_pkg_dir/$_snap_id"

  if [ ! -d "$_lroot" ]; then
    vdkv_json_error "root_not_found" "Backup root does not exist"
    return 1
  fi
  if [ -L "$_pkg_dir" ] || [ -L "$_snap_dir" ]; then
    vdkv_json_error "symlink_rejected" "Refusing to delete symlinked snapshot path"
    return 1
  fi
  if [ ! -d "$_snap_dir" ]; then
    vdkv_json_error "snapshot_not_found" "Snapshot directory does not exist"
    return 1
  fi

  # Canonical prefix containment check (blocks any symlink escape)
  _canon_root=$(CDPATH= cd -P -- "$_lroot" 2>/dev/null && pwd) || {
    vdkv_json_error "invalid_path" "Unable to resolve canonical backup root"
    return 1
  }
  _canon_snap=$(CDPATH= cd -P -- "$_snap_dir" 2>/dev/null && pwd) || {
    vdkv_json_error "invalid_path" "Unable to resolve canonical snapshot path"
    return 1
  }
  case "$_canon_snap" in
    "$_canon_root/$_pkg/$_snap_id") ;;
    *)
      vdkv_json_error "path_escape_rejected" "Resolved snapshot escapes backup root"
      return 1
      ;;
  esac

  # Ensure target actually looks like a VD-KeyVault or Neo Backup snapshot
  _is_snap=0
  if [ -f "$_snap_dir/manifest.json" ] || [ -f "$_pkg_dir/${_snap_id}.properties" ] || \
     [ -f "$_snap_dir/data.tar.zst" ] || [ -f "$_snap_dir/data.tar.gz" ] || [ -f "$_snap_dir/data.tar" ] || \
     [ -f "$_snap_dir/base.apk" ] || [ -d "$_snap_dir/apk" ]; then
    _is_snap=1
  else
    for _probe in "$_snap_dir"/*.properties "$_snap_dir"/*.tar.* "$_snap_dir"/*.apk; do
      if [ -f "$_probe" ]; then _is_snap=1; break; fi
    done
  fi
  if [ "$_is_snap" != "1" ]; then
    vdkv_json_error "not_a_snapshot" "Directory does not appear to be a valid backup snapshot"
    return 1
  fi

  rm -rf -- "$_snap_dir" || {
    vdkv_json_error "delete_failed" "Failed to delete snapshot directory"
    return 1
  }
  [ -f "$_pkg_dir/${_snap_id}.properties" ] && rm -f -- "$_pkg_dir/${_snap_id}.properties" 2>/dev/null || true
  rmdir "$_pkg_dir" 2>/dev/null || true

  printf '{"ok":true,"deleted":true,"package":"%s","snapshot_id":"%s","path":"%s"}\n' \
    "$(vdkv_json_escape "$_pkg")" "$(vdkv_json_escape "$_snap_id")" "$(vdkv_json_escape "$_snap_dir")"
  return 0
}

# --- SQLite helper for snapshot verification ----------------------------------
_vdkv_backup_sqlite3() {
  if [ -n "${VDKV_SQLITE3:-}" ] && [ -x "$VDKV_SQLITE3" ]; then
    "$VDKV_SQLITE3" "$@"
    return $?
  fi
  if vdkv_is_arm64 && [ -x "$VDKV_BIN_DIR/sqlite3" ]; then
    LD_LIBRARY_PATH="$VDKV_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$VDKV_BIN_DIR/sqlite3" "$@"
    return $?
  fi
  if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 "$@"
    return $?
  fi
  return 127
}

# --- verify_snapshot [<root>] <pkg> <snap_id> ---------------------------------
# Cryptographically verifies manifest SHA-256 checksums (or Neo Backup archive
# headers + TarSlip safety), Keystore SQLite integrity, and OMK vault seed match.
verify_snapshot() {
  _req_root="${1:-}"
  _pkg="${2:-}"
  _snap_id="${3:-}"

  if [ "$#" -eq 2 ]; then
    _pkg="$1"
    _snap_id="$2"
    _req_root=$(storage_get_backup_root)
  fi

  _lroot=$(storage_sanitize_path "$_req_root") || {
    vdkv_json_error "invalid_path" "Invalid or unsafe backup root path"
    return 1
  }
  if ! vdkv_validate_pkg "$_pkg"; then
    vdkv_json_error "invalid_package" "Invalid Android package name"
    return 1
  fi
  if ! vdkv_validate_snap_id "$_snap_id"; then
    vdkv_json_error "invalid_snapshot_id" "Invalid or unsafe snapshot ID"
    return 1
  fi

  _proot=$(storage_to_phys_path "$_lroot")
  _pkg_dir="$_proot/$_pkg"
  _snap_dir="$_pkg_dir/$_snap_id"

  if [ ! -d "$_proot" ]; then
    vdkv_json_error "root_not_found" "Backup root does not exist"
    return 1
  fi
  if [ -L "$_pkg_dir" ] || [ -L "$_snap_dir" ]; then
    vdkv_json_error "symlink_rejected" "Refusing to verify symlinked snapshot path"
    return 1
  fi
  if [ ! -d "$_snap_dir" ]; then
    vdkv_json_error "snapshot_not_found" "Snapshot directory does not exist"
    return 1
  fi

  _canon_root=$(CDPATH= cd -P -- "$_proot" 2>/dev/null && pwd) || {
    vdkv_json_error "invalid_path" "Unable to resolve canonical backup root"
    return 1
  }
  _canon_snap=$(CDPATH= cd -P -- "$_snap_dir" 2>/dev/null && pwd) || {
    vdkv_json_error "invalid_path" "Unable to resolve canonical snapshot path"
    return 1
  }
  case "$_canon_snap" in
    "$_canon_root/$_pkg/$_snap_id") ;;
    *)
      vdkv_json_error "path_escape_rejected" "Resolved snapshot escapes backup root"
      return 1
      ;;
  esac

  _fmt="neobackup"
  [ -f "$_snap_dir/manifest.json" ] && _fmt="vdkv"

  _files_checked=0
  _failed_list=""
  _valid="true"

  _vtd=$(vdkv_mktemp_dir "vdkv_vsnap") || {
    vdkv_json_error "tmp_failed" "Unable to create temp directory"
    return 1
  }

  if [ "$_fmt" = "vdkv" ]; then
    # Reject truncated/malformed manifest.json immediately
    if ! awk '
      { buf = buf $0 }
      END {
        gsub(/[ \t\r\n]+/, "", buf)
        exit (substr(buf, 1, 1) == "{" && substr(buf, length(buf), 1) == "}") ? 0 : 1
      }
    ' "$_snap_dir/manifest.json"; then
      _valid="false"
      _failed_list="${_failed_list}${_failed_list:+
}manifest.json:corrupt_json"
    fi

    # Verify every file listed in manifest.json (including entries with missing/empty sha256!)
    awk '
      { buf = buf $0 "\n" }
      END {
        rest = buf
        if (!match(rest, /"files"[ \t\r\n]*:[ \t\r\n]*\[/)) exit 0
        rest = substr(rest, RSTART + RLENGTH)
        if (match(rest, /\]/)) {
          rest = substr(rest, 1, RSTART - 1)
        }
        while (match(rest, /\{[^}]*\}/)) {
          obj = substr(rest, RSTART, RLENGTH)
          rest = substr(rest, RSTART + RLENGTH)
          p = ""; h = ""
          if (match(obj, /"path"[ \t\r\n]*:[ \t\r\n]*"[^"]*"/)) {
            p = substr(obj, RSTART, RLENGTH)
            sub(/^[^:]*:[ \t\r\n]*"/, "", p); sub(/"$/, "", p)
          }
          if (match(obj, /"sha256"[ \t\r\n]*:[ \t\r\n]*"[^"]*"/)) {
            h = substr(obj, RSTART, RLENGTH)
            sub(/^[^:]*:[ \t\r\n]*"/, "", h); sub(/"$/, "", h)
          }
          if (p != "") print p "\t" tolower(h)
        }
      }
    ' "$_snap_dir/manifest.json" > "$_vtd/pairs.tsv"

    while IFS='	' read -r _vp _vh; do
      [ -n "$_vp" ] || continue
      _files_checked=$((_files_checked + 1))
      case "$_vp" in
        /*|*..*|*\\*)
          _valid="false"
          _failed_list="${_failed_list}${_failed_list:+
}${_vp}:unsafe_path"
          continue
          ;;
      esac
      case "$_vh" in
        ""|*[!0123456789abcdef]*)
          _valid="false"
          _failed_list="${_failed_list}${_failed_list:+
}${_vp}:missing_sha256"
          continue
          ;;
      esac
      if [ "${#_vh}" -ne 64 ]; then
        _valid="false"
        _failed_list="${_failed_list}${_failed_list:+
}${_vp}:invalid_sha256"
        continue
      fi
      if [ ! -f "$_snap_dir/$_vp" ]; then
        _valid="false"
        _failed_list="${_failed_list}${_failed_list:+
}${_vp}:missing"
        continue
      fi
      _got=$(vdkv_sha256_file "$_snap_dir/$_vp" 2>/dev/null || echo "")
      if [ "$_got" != "$_vh" ]; then
        _valid="false"
        _failed_list="${_failed_list}${_failed_list:+
}${_vp}:sha256_mismatch"
      fi
    done < "$_vtd/pairs.tsv"
  else
    # Neo Backup snapshot: full decompressor integrity test + tar listing + TarSlip traversal safety
    for _arch in "$_snap_dir"/*.tar.zst "$_snap_dir"/*.tar.gz "$_snap_dir"/*.tar; do
      [ -f "$_arch" ] || continue
      _aname="${_arch##*/}"
      _files_checked=$((_files_checked + 1))
      if ! _vdkv_test_archive_stream "$_arch"; then
        _valid="false"
        _failed_list="${_failed_list}${_failed_list:+
}${_aname}:corrupt_archive"
        continue
      fi
      _dec_err="$_vtd/dec_err"
      rm -f "$_dec_err"
      _lst=$({ _vdkv_cat_archive_tar "$_arch" 2>/dev/null || : > "$_dec_err"; } | vdkv_tar -tf - 2>/dev/null)
      if [ $? -ne 0 ] || [ -f "$_dec_err" ]; then
        _valid="false"
        _failed_list="${_failed_list}${_failed_list:+
}${_aname}:corrupt_archive"
        continue
      fi
      if printf '%s\n' "$_lst" | awk '
        {
          p = $0; gsub(/\r/, "", p)
          if (p ~ /^\// || p == ".." || p ~ /^\.\.\// || p ~ /\/\.\.\// || p ~ /\/\.\.$/) {
            bad = 1; exit
          }
        }
        END { exit bad ? 0 : 1 }
      '; then
        _valid="false"
        _failed_list="${_failed_list}${_failed_list:+
}${_aname}:unsafe_path"
      fi
    done
    for _apkf in "$_snap_dir"/*.apk; do
      [ -f "$_apkf" ] || continue
      _files_checked=$((_files_checked + 1))
      if [ ! -s "$_apkf" ]; then
        _valid="false"
        _failed_list="${_failed_list}${_failed_list:+
}${_apkf##*/}:empty_apk"
      fi
    done
  fi

  # Reject empty directories with zero verifiable backup files
  if [ "$_files_checked" -eq 0 ]; then
    _valid="false"
    _failed_list="${_failed_list}${_failed_list:+
}snapshot:no_verifiable_files"
  fi

  # Keystore SQLite integrity + schema verification + OMK Master Vault seed match
  _ks_integrity="na"
  _vault_match="na"
  if [ -f "$_snap_dir/keystore_rows.sqlite" ]; then
    if [ ! -s "$_snap_dir/keystore_rows.sqlite" ]; then
      _ks_integrity="corrupt"
      _valid="false"
      _failed_list="${_failed_list}${_failed_list:+
}keystore_rows.sqlite:sqlite_empty"
    else
      _sq_out=$(_vdkv_backup_sqlite3 "$_snap_dir/keystore_rows.sqlite" "PRAGMA integrity_check;" 2>&1)
      _sq_rc=$?
      _sq_clean=$(printf '%s' "$_sq_out" | tr -d '\r' | awk 'NF > 0 { n++; last = $0 } END { if (n == 1) print last; else print "" }')
      if [ "$_sq_rc" -eq 127 ]; then
        _ks_integrity="unavailable"
      elif [ "$_sq_rc" -eq 0 ] && [ "$_sq_clean" = "ok" ]; then
        _has_ke=$(_vdkv_backup_sqlite3 "$_snap_dir/keystore_rows.sqlite" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='keyentry';" 2>/dev/null | tr -d '\r')
        if [ "$_has_ke" = "1" ]; then
          _ks_integrity="ok"
        else
          _ks_integrity="corrupt"
          _valid="false"
          _failed_list="${_failed_list}${_failed_list:+
}keystore_rows.sqlite:missing_keyentry_table"
        fi
      else
        _ks_integrity="corrupt"
        _valid="false"
        _failed_list="${_failed_list}${_failed_list:+
}keystore_rows.sqlite:sqlite_corrupt"
      fi
    fi

    if [ -r "$_snap_dir/omk_meta.json" ]; then
      _snap_seed=$(awk '
        /"config_sha256"[ \t\r\n]*:[ \t\r\n]*"[^"]*"/ {
          if (match($0, /"config_sha256"[ \t\r\n]*:[ \t\r\n]*"[^"]*"/)) {
            s = substr($0, RSTART, RLENGTH)
            sub(/^[^:]*:[ \t\r\n]*"/, "", s); sub(/"$/, "", s)
            print tolower(s); exit
          }
        }
      ' "$_snap_dir/omk_meta.json" 2>/dev/null)
      if [ -n "$_snap_seed" ]; then
        _v_cfg="$_proot/_omk_vault/config.toml"
        _v_meta="$_proot/_omk_vault/vault_meta.json"
        if [ -f "$_v_cfg" ]; then
          _v_seed=$(vdkv_sha256_file "$_v_cfg" 2>/dev/null || echo "")
          if [ "$_v_seed" = "$_snap_seed" ]; then
            _vault_match="match"
          else
            _vault_match="mismatch"
            _valid="false"
          fi
        elif [ -f "$_v_meta" ]; then
          _v_seed=$(awk '
            /"config_sha256"[ \t\r\n]*:[ \t\r\n]*"[^"]*"/ {
              if (match($0, /"config_sha256"[ \t\r\n]*:[ \t\r\n]*"[^"]*"/)) {
                s = substr($0, RSTART, RLENGTH)
                sub(/^[^:]*:[ \t\r\n]*"/, "", s); sub(/"$/, "", s)
                print tolower(s); exit
              }
            }
          ' "$_v_meta" 2>/dev/null)
          if [ -n "$_v_seed" ] && [ "$_v_seed" = "$_snap_seed" ]; then
            _vault_match="match"
          else
            _vault_match="mismatch"
            _valid="false"
          fi
        else
          _vault_match="vault_missing"
          _valid="false"
        fi
      fi
    fi
  fi

  rm -rf "$_vtd"

  _failed_json=$(printf '%s\n' "$_failed_list" | awk '
    function jesc(s) { gsub(/\\/,"\\\\",s); gsub(/"/,"\\\"",s); gsub(/\r/,"",s); return s }
    BEGIN { printf "["; first = 1 }
    NF > 0 {
      if (!first) printf ","
      printf "\"%s\"", jesc($0)
      first = 0
    }
    END { printf "]" }
  ')

  if [ "$_valid" = "true" ]; then
    _msg_en="Verified ${_files_checked} file(s) successfully. Snapshot integrity is intact."
    _msg_ar="تم التحقق من ${_files_checked} ملف/ملفات بنجاح. سلامة النسخة الاحتياطية مؤكدة."
  elif [ "$_vault_match" = "mismatch" ]; then
    _msg_en="Warning: Snapshot Keystore seed does not match _omk_vault/config.toml in this folder!"
    _msg_ar="تحذير: بذرة Keystore في هذه النسخة لا تطابق ملف _omk_vault/config.toml في هذا المجلد!"
  elif [ "$_vault_match" = "vault_missing" ]; then
    _msg_en="Warning: Snapshot contains Keystore keys, but _omk_vault is missing from this folder. Back up Master OMK Vault before formatting."
    _msg_ar="تحذير: النسخة تحتوي على مفاتيح Keystore، لكن مجلد _omk_vault مفقود من هذا المسار. انسخ خزينة OMK الرئيسية قبل الفرمتة."
  else
    _msg_en="Integrity verification failed! One or more snapshot files are missing or corrupted."
    _msg_ar="فشل التحقق من السلامة! يوجد ملف واحد أو أكثر مفقود أو تالف داخل النسخة."
  fi

  printf '{"ok":true,"valid":%s,"package":"%s","snapshot_id":"%s","format":"%s","files_checked":%d,"failed_files":%s,"keystore_integrity":"%s","vault_seed_match":"%s","message_en":"%s","message_ar":"%s"}\n' \
    "$_valid" "$(vdkv_json_escape "$_pkg")" "$(vdkv_json_escape "$_snap_id")" \
    "$_fmt" "$_files_checked" "$_failed_json" "$_ks_integrity" "$_vault_match" \
    "$(vdkv_json_escape "$_msg_en")" "$(vdkv_json_escape "$_msg_ar")"
  return 0
}

# --- clear_app_data <pkg> -----------------------------------------------------
# Safe user-app-only data reset to regenerate hardware-bound keys into OMK.
# Strictly blocks GMS, system packages (uid < 10000), and root/Vector managers.
clear_app_data() {
  _pkg="${1:-}"
  if ! vdkv_validate_pkg "$_pkg"; then
    printf '{"ok":false,"error":"invalid_package","package":"%s","message_en":"Invalid Android package name.","message_ar":"اسم حزمة أندرويد غير صالح."}\n' \
      "$(vdkv_json_escape "$_pkg")"
    return 1
  fi

  case "$_pkg" in
    android|com.android.systemui|com.android.settings|com.google.android.gms|com.google.android.gsf|com.android.vending|com.akram.portablekeystore|me.weishu.kernelsu|com.rifsxd.ksunext|com.topjohnwu.magisk|me.bmax.apatch)
      printf '{"ok":false,"blocked":true,"error":"protected_package","package":"%s","message_en":"Blocked: refusing to clear data for protected system/GMS/root package %s.","message_ar":"محظور للحماية: لا يمكن مسح بيانات حزمة النظام/GMS/الروت المحمية %s."}\n' \
        "$_pkg" "$_pkg" "$_pkg"
      return 2
      ;;
  esac

  _uid=$(vdkv_resolve_pkg_uid "$_pkg" 2>/dev/null || echo "")
  if ! vdkv_validate_uint "$_uid"; then
    printf '{"ok":false,"error":"package_not_installed","package":"%s","message_en":"Package %s is not installed.","message_ar":"التطبيق %s غير مثبت."}\n' \
      "$_pkg" "$_pkg" "$_pkg"
    return 1
  fi
  if [ "$_uid" -lt 10000 ] 2>/dev/null; then
    printf '{"ok":false,"blocked":true,"error":"system_uid_blocked","package":"%s","uid":%s,"message_en":"Blocked: refusing to clear data for system UID package %s.","message_ar":"محظور للحماية: لا يمكن مسح بيانات تطبيق نظام %s."}\n' \
      "$_pkg" "$_uid" "$_pkg" "$_pkg"
    return 2
  fi

  # Fail-CLOSED third-party user-app check: never proceed if pm list packages -3 fails or is empty!
  _user_list=$(vdkv_pm list packages -3 2>/dev/null)
  _ul_rc=$?
  if [ "$_ul_rc" -ne 0 ] || [ -z "$_user_list" ]; then
    printf '{"ok":false,"blocked":true,"error":"user_package_check_failed","package":"%s","message_en":"Blocked: unable to verify that %s is a third-party user app (pm list packages -3 failed).","message_ar":"محظور للحماية: تعذّر التحقق من أن %s تطبيق مستخدم خارجي (فشل pm list packages -3)."}\n' \
      "$_pkg" "$_pkg" "$_pkg"
    return 2
  fi
  if ! printf '%s\n' "$_user_list" | awk -v p="$_pkg" '
    { gsub(/\r/, ""); sub(/^package:/, ""); sub(/[ \t].*$/, ""); if ($0 == p) { f=1; exit } }
    END { exit f ? 0 : 1 }
  '; then
    printf '{"ok":false,"blocked":true,"error":"system_package_blocked","package":"%s","message_en":"Blocked: only third-party user apps can be cleared from VD-KeyVault.","message_ar":"محظور للحماية: مسح البيانات متاح فقط لتطبيقات المستخدم المثبتة."}\n' \
      "$_pkg"
    return 2
  fi

  _cout=$(vdkv_pm clear "$_pkg" 2>&1)
  _crc=$?
  _clear_failed=0
  [ "$_crc" -ne 0 ] && _clear_failed=1
  case "$(printf '%s' "$_cout" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')" in
    *failed*|*error*|*exception*|*securityexception*) _clear_failed=1 ;;
  esac
  if [ "$_clear_failed" -ne 0 ]; then
    printf '{"ok":false,"error":"pm_clear_failed","package":"%s","detail":"%s","message_en":"Failed to clear data for %s.","message_ar":"تعذّر مسح بيانات التطبيق %s."}\n' \
      "$_pkg" "$(vdkv_json_escape "$_cout")" "$_pkg" "$_pkg"
    return 1
  fi

  printf '{"ok":true,"package":"%s","uid":%s,"cleared":true,"message_en":"Cleared data for %s. Re-open the app and log in once, then re-inspect.","message_ar":"تم مسح بيانات %s. افتح التطبيق وسجّل الدخول مرة واحدة ثم أعد الفحص."}\n' \
    "$_pkg" "$_uid" "$_pkg" "$_pkg"
  return 0
}

# --- CLI Entrypoint -----------------------------------------------------------
vdkv_backup_main() {
  _cmd="${1:-}"
  [ -n "$_cmd" ] && shift
  case "$_cmd" in
    list-apps|list_apps)                list_apps "$@" ;;
    backup-app|backup_app|backup)       backup_app "$@" ;;
    restore-app|restore_app|restore)    restore_app "$@" ;;
    delete-snapshot|delete_snapshot)    delete_snapshot "$@" ;;
    verify-snapshot|verify_snapshot)    verify_snapshot "$@" ;;
    clear-app-data|clear_app_data)      clear_app_data "$@" ;;
    *)
      vdkv_json_error "unknown_command" "Usage: vdkv-backup.sh <list-apps|backup-app|restore-app|delete-snapshot|verify-snapshot|clear-app-data> [args]"
      return 1
      ;;
  esac
}

if [ "${VDKV_BACKUP_LIB_ONLY:-0}" != "1" ]; then
  case "$(basename -- "$0" 2>/dev/null)" in
    vdkv-backup.sh)
      vdkv_backup_main "$@"
      exit $?
      ;;
  esac
fi
