#!/system/bin/sh
# ==============================================================================
#  VD-KeyVault :: Storage, Config, Folder Picker & Backup Scanner
#  File: common/vdkv-storage.sh
#  100% POSIX / Android mksh compatible (zero Python dependency, LF-only).
#  Can be sourced as a library (VDKV_STORAGE_LIB_ONLY=1) or run as a JSON CLI.
# ==============================================================================

# --- Environment & Path Initialization ----------------------------------------
vdkv_storage_init_env() {
  if [ -z "${VDKV_MODDIR:-}" ]; then
    if [ -n "${MODDIR:-}" ]; then
      VDKV_MODDIR="$MODDIR"
    else
      _vs_self_dir=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
      case "$_vs_self_dir" in
        */common) VDKV_MODDIR="${_vs_self_dir%/common}" ;;
        *)        VDKV_MODDIR="/data/adb/modules/vd_keyvault" ;;
      esac
    fi
  fi

  VDKV_BIN_DIR="${VDKV_BIN_DIR:-$VDKV_MODDIR/bin/arm64-v8a}"
  VDKV_LIB_DIR="${VDKV_LIB_DIR:-$VDKV_BIN_DIR/lib}"
  VDKV_STATE_DIR="${VDKV_STATE_DIR:-/data/adb/vdkv}"
  VDKV_CONFIG_FILE="${VDKV_CONFIG_FILE:-$VDKV_STATE_DIR/config}"
  VDKV_JOBS_DIR="${VDKV_JOBS_DIR:-$VDKV_STATE_DIR/jobs}"
  VDKV_STAGING_DIR="${VDKV_STAGING_DIR:-$VDKV_STATE_DIR/staging}"
  VDKV_LOGS_DIR="${VDKV_LOGS_DIR:-$VDKV_STATE_DIR/logs}"
  VDKV_CACHE_DIR="${VDKV_CACHE_DIR:-$VDKV_STATE_DIR/cache}"
  VDKV_TMP_DIR="${VDKV_TMP_DIR:-/data/local/tmp}"
  VDKV_FUSE_BYPASS="${VDKV_FUSE_BYPASS:-auto}"

  if [ ! -d "$VDKV_TMP_DIR" ] || [ ! -w "$VDKV_TMP_DIR" ]; then
    VDKV_TMP_DIR="${TMPDIR:-/tmp}"
  fi
}

vdkv_storage_init_env

# --- Architecture & Isolated Binary Helpers -----------------------------------
# Never export LD_LIBRARY_PATH globally: Termux .so libs break Android app_process tools.
vdkv_is_arm64() {
  case "$(uname -m 2>/dev/null)" in
    aarch64|arm64) return 0 ;;
    *) return 1 ;;
  esac
}

vdkv_find_busybox() {
  if [ -n "${VDKV_BUSYBOX_BIN:-}" ] && [ -x "$VDKV_BUSYBOX_BIN" ]; then
    printf '%s\n' "$VDKV_BUSYBOX_BIN"
    return 0
  fi
  for _bb in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
    if [ -x "$_bb" ]; then
      printf '%s\n' "$_bb"
      return 0
    fi
  done
  if command -v busybox >/dev/null 2>&1; then
    command -v busybox
    return 0
  fi
  return 1
}

vdkv_jq() {
  if [ -n "${VDKV_JQ_BIN:-}" ] && [ -x "$VDKV_JQ_BIN" ]; then
    "$VDKV_JQ_BIN" "$@"
    return $?
  fi
  if vdkv_is_arm64 && [ -x "$VDKV_BIN_DIR/jq" ]; then
    LD_LIBRARY_PATH="$VDKV_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$VDKV_BIN_DIR/jq" "$@"
    return $?
  fi
  if command -v jq >/dev/null 2>&1; then
    jq "$@"
    return $?
  fi
  return 127
}

vdkv_mktemp_dir() {
  _prefix="${1:-vdkv_tmp}"
  _base="$VDKV_TMP_DIR"
  mkdir -p "$_base" 2>/dev/null || _base="/tmp"
  _try=0
  while [ "$_try" -lt 20 ]; do
    _dir="$_base/${_prefix}_$$_${_try}_$(date +%s 2>/dev/null || echo 0)"
    if mkdir "$_dir" 2>/dev/null; then
      chmod 0700 "$_dir" 2>/dev/null || true
      printf '%s\n' "$_dir"
      return 0
    fi
    _try=$((_try + 1))
  done
  return 1
}

# --- Strict Input Validation & JSON Helpers -----------------------------------
vdkv_validate_pkg() {
  _vp="$1"
  [ -n "$_vp" ] || return 1
  case "$_vp" in
    [abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ]*) ;;
    *) return 1 ;;
  esac
  case "$_vp" in
    *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.]*) return 1 ;;
    *..*|*.) return 1 ;;
    *.*) return 0 ;;
    *) return 1 ;;
  esac
}

vdkv_validate_snap_id() {
  _vs="$1"
  [ -n "$_vs" ] || return 1
  case "$_vs" in
    .|..|.*|*..*|*/*|*\\*) return 1 ;;
    *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]*) return 1 ;;
    *) return 0 ;;
  esac
}

vdkv_validate_uint() {
  case "$1" in
    ""|*[!0123456789]*) return 1 ;;
    *) return 0 ;;
  esac
}

vdkv_sanitize_label() {
  printf '%s' "$1" | awk '
    {
      gsub(/[^A-Za-z0-9._-]+/, "_")
      gsub(/__+/, "_")
      gsub(/^[\._-]+/, "")
      gsub(/[\._-]+$/, "")
      if (length($0) > 32) $0 = substr($0, 1, 32)
      gsub(/[\._-]+$/, "")
      printf "%s", $0
      exit
    }
  '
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

vdkv_json_error() {
  _code="$1"
  _msg="$2"
  printf '{"ok":false,"error":"%s","message":"%s"}\n' \
    "$(vdkv_json_escape "$_code")" "$(vdkv_json_escape "$_msg")"
}

# Strictly sanitize an absolute POSIX path and reject traversal/control chars.
storage_sanitize_path() {
  _raw="$1"
  [ -n "$_raw" ] || return 1

  # Reject CR, LF, TAB, backslash
  case "$_raw" in
    *"
"*|*"	"*|*"\\"*|*"$(printf '\r')"*) return 1 ;;
  esac

  # Must be absolute
  case "$_raw" in
    /*) ;;
    *) return 1 ;;
  esac

  # Reject any '..' traversal segment before normalization
  case "$_raw" in
    ..|*/..|../*|*/../*) return 1 ;;
  esac

  # Collapse repeated slashes, drop '/./' segments, trim trailing slash (keep '/')
  _norm=$(printf '%s\n' "$_raw" | awk '
    {
      p = $0
      gsub(/\/+/, "/", p)
      while (gsub(/\/\.\//, "/", p) > 0) {}
      sub(/\/\.$/, "", p)
      if (length(p) > 1) sub(/\/+$/, "", p)
      if (p == "") p = "/"
      print p
      exit
    }
  ')

  # Re-verify after normalization
  case "$_norm" in
    ""|..|*/..|../*|*/../*) return 1 ;;
    /*) ;;
    *) return 1 ;;
  esac

  printf '%s\n' "$_norm"
  return 0
}

storage_parent_path() {
  _sp="$1"
  if [ "$_sp" = "/" ] || [ -z "$_sp" ]; then
    printf '/\n'
    return 0
  fi
  _par="${_sp%/*}"
  [ -z "$_par" ] && _par="/"
  printf '%s\n' "$_par"
}

# Map logical Android /sdcard or /storage paths to direct lower FS for fast read-only scans.
storage_to_phys_path() {
  _lp="$1"
  if [ "$VDKV_FUSE_BYPASS" = "0" ]; then
    printf '%s\n' "$_lp"
    return 0
  fi
  if [ "$VDKV_FUSE_BYPASS" = "1" ] || { [ -d /data/media/0 ] && [ "$(id -u 2>/dev/null)" = "0" ]; }; then
    case "$_lp" in
      /sdcard)
        [ -d /data/media/0 ] && { printf '/data/media/0\n'; return 0; }
        ;;
      /sdcard/*)
        [ -d /data/media/0 ] && { printf '/data/media/0/%s\n' "${_lp#/sdcard/}"; return 0; }
        ;;
      /storage/emulated/0)
        [ -d /data/media/0 ] && { printf '/data/media/0\n'; return 0; }
        ;;
      /storage/emulated/0/*)
        [ -d /data/media/0 ] && { printf '/data/media/0/%s\n' "${_lp#/storage/emulated/0/}"; return 0; }
        ;;
      /storage/*)
        _rest="${_lp#/storage/}"
        _vol="${_rest%%/*}"
        case "$_vol" in
          ""|emulated|self) ;;
          *)
            if [ -d "/mnt/media_rw/$_vol" ]; then
              if [ "$_rest" = "$_vol" ]; then
                printf '/mnt/media_rw/%s\n' "$_vol"
              else
                printf '/mnt/media_rw/%s/%s\n' "$_vol" "${_rest#*/}"
              fi
              return 0
            fi
            ;;
        esac
        ;;
    esac
  fi
  printf '%s\n' "$_lp"
  return 0
}

# --- Config Management (/data/adb/vdkv/config) --------------------------------
vdkv_storage_ensure_config() {
  _cfg_dir=$(dirname -- "$VDKV_CONFIG_FILE")
  mkdir -p "$_cfg_dir" 2>/dev/null || true
  chmod 0700 "$_cfg_dir" 2>/dev/null || true
  if [ ! -f "$VDKV_CONFIG_FILE" ] || [ ! -s "$VDKV_CONFIG_FILE" ]; then
    _tmp="$VDKV_CONFIG_FILE.init.$$"
    cat > "$_tmp" <<'EOF'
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
    mv -f "$_tmp" "$VDKV_CONFIG_FILE" 2>/dev/null || { rm -f "$_tmp" 2>/dev/null; return 1; }
    chmod 0600 "$VDKV_CONFIG_FILE" 2>/dev/null || true
  fi
  return 0
}

# Extract config fields via pure POSIX awk (works with both pretty & compact JSON).
# Prints lines: KEY=VALUE (with multiple FAVORITE= lines).
vdkv_config_dump_kv() {
  vdkv_storage_ensure_config || return 1
  awk '
    function unesc(s) {
      gsub(/\\"/, "\"", s)
      gsub(/\\\//, "/", s)
      gsub(/\\\\/, "\\", s)
      return s
    }
    function extract_str(txt, key,    pat, rest, pos, out, i, c, esc) {
      pat = "\"" key "\"[ \t\r\n]*:[ \t\r\n]*\""
      if (!match(txt, pat)) return ""
      rest = substr(txt, RSTART + RLENGTH)
      out = ""
      esc = 0
      for (i = 1; i <= length(rest); i++) {
        c = substr(rest, i, 1)
        if (esc) { out = out "\\" c; esc = 0; continue }
        if (c == "\\") { esc = 1; continue }
        if (c == "\"") break
        out = out c
      }
      return unesc(out)
    }
    function extract_int(txt, key,    pat, rest) {
      pat = "\"" key "\"[ \t\r\n]*:[ \t\r\n]*[0-9]+"
      if (!match(txt, pat)) return ""
      rest = substr(txt, RSTART, RLENGTH)
      sub(/^[^:]*:[ \t\r\n]*/, "", rest)
      return rest
    }
    {
      buf = buf $0 "\n"
    }
    END {
      br = extract_str(buf, "backup_root")
      if (br == "") br = "/sdcard/Download/VDKeyVault"
      comp = extract_str(buf, "compression")
      if (comp != "zstd" && comp != "gzip" && comp != "none") comp = "zstd"
      ks = extract_int(buf, "keep_snapshots")
      if (ks == "") ks = "5"
      lang = extract_str(buf, "language")
      if (lang != "auto" && lang != "en" && lang != "ar") lang = "auto"
      th = extract_str(buf, "theme")
      if (th != "auto" && th != "dark" && th != "light") th = "auto"

      print "BACKUP_ROOT=" br
      print "COMPRESSION=" comp
      print "KEEP_SNAPSHOTS=" ks
      print "LANGUAGE=" lang
      print "THEME=" th

      if (match(buf, /"favorites"[ \t\r\n]*:[ \t\r\n]*\[/)) {
        rest = substr(buf, RSTART + RLENGTH)
        in_str = 0; esc = 0; cur = ""
        for (i = 1; i <= length(rest); i++) {
          c = substr(rest, i, 1)
          if (in_str) {
            if (esc) { cur = cur "\\" c; esc = 0; continue }
            if (c == "\\") { esc = 1; continue }
            if (c == "\"") {
              in_str = 0
              val = unesc(cur)
              if (val != "" && !(val in seen_fav)) {
                seen_fav[val] = 1
                print "FAVORITE=" val
              }
              cur = ""
              continue
            }
            cur = cur c
          } else {
            if (c == "]") break
            if (c == "\"") { in_str = 1; cur = "" }
          }
        }
      }
    }
  ' "$VDKV_CONFIG_FILE" 2>/dev/null
}

storage_get_backup_root() {
  _br=$(vdkv_config_dump_kv | awk -F= '$1=="BACKUP_ROOT"{sub(/^BACKUP_ROOT=/,""); print; exit}')
  if [ -z "$_br" ]; then
    _br="/sdcard/Download/VDKeyVault"
  fi
  printf '%s\n' "$_br"
}

storage_get_compression() {
  _c=$(vdkv_config_dump_kv | awk -F= '$1=="COMPRESSION"{sub(/^COMPRESSION=/,""); print; exit}')
  case "$_c" in
    zstd|gzip|none) ;;
    *) _c="zstd" ;;
  esac
  printf '%s\n' "$_c"
}

vdkv_write_config_atomic() {
  _w_root="$1"
  _w_comp="$2"
  _w_keep="$3"
  _w_lang="$4"
  _w_theme="$5"
  _w_favs_file="$6"

  _cfg_dir=$(dirname -- "$VDKV_CONFIG_FILE")
  mkdir -p "$_cfg_dir" 2>/dev/null || true
  _tmp="$VDKV_CONFIG_FILE.tmp.$$"

  _fav_json="[]"
  if [ -f "$_w_favs_file" ] && [ -s "$_w_favs_file" ]; then
    _fav_json=$(awk '
      function jesc(s) {
        gsub(/\\/, "\\\\", s)
        gsub(/"/, "\\\"", s)
        gsub(/\r/, "\\r", s)
        gsub(/\t/, "\\t", s)
        return s
      }
      NF > 0 {
        if (!($0 in seen)) {
          seen[$0] = 1
          items[++n] = $0
        }
      }
      END {
        if (n == 0) { printf "[]"; exit }
        printf "[\n"
        for (i = 1; i <= n; i++) {
          printf "    \"%s\"%s\n", jesc(items[i]), (i < n ? "," : "")
        }
        printf "  ]"
      }
    ' "$_w_favs_file")
  fi

  cat > "$_tmp" <<EOF
{
  "schema_version": 1,
  "backup_root": "$(vdkv_json_escape "$_w_root")",
  "favorites": $_fav_json,
  "compression": "$(vdkv_json_escape "$_w_comp")",
  "keep_snapshots": $_w_keep,
  "language": "$(vdkv_json_escape "$_w_lang")",
  "theme": "$(vdkv_json_escape "$_w_theme")"
}
EOF
  if [ ! -s "$_tmp" ]; then
    rm -f "$_tmp" 2>/dev/null
    return 1
  fi
  mv -f "$_tmp" "$VDKV_CONFIG_FILE" 2>/dev/null || { rm -f "$_tmp" 2>/dev/null; return 1; }
  chmod 0600 "$VDKV_CONFIG_FILE" 2>/dev/null || true
  return 0
}

config_get() {
  vdkv_storage_ensure_config || {
    vdkv_json_error "config_init_failed" "Unable to initialize config file"
    return 1
  }
  _td=$(vdkv_mktemp_dir "vdkv_cfg") || {
    vdkv_json_error "tmp_failed" "Unable to create temp directory"
    return 1
  }
  vdkv_config_dump_kv > "$_td/kv.txt"
  _root=$(awk -F= '$1=="BACKUP_ROOT"{sub(/^BACKUP_ROOT=/,""); print; exit}' "$_td/kv.txt")
  _comp=$(awk -F= '$1=="COMPRESSION"{sub(/^COMPRESSION=/,""); print; exit}' "$_td/kv.txt")
  _keep=$(awk -F= '$1=="KEEP_SNAPSHOTS"{sub(/^KEEP_SNAPSHOTS=/,""); print; exit}' "$_td/kv.txt")
  _lang=$(awk -F= '$1=="LANGUAGE"{sub(/^LANGUAGE=/,""); print; exit}' "$_td/kv.txt")
  _theme=$(awk -F= '$1=="THEME"{sub(/^THEME=/,""); print; exit}' "$_td/kv.txt")
  awk -F= '$1=="FAVORITE"{sub(/^FAVORITE=/,""); print}' "$_td/kv.txt" > "$_td/favs.txt"

  _favs_json=$(awk '
    function jesc(s) {
      gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); gsub(/\r/, "\\r", s); gsub(/\t/, "\\t", s)
      return s
    }
    NF > 0 { arr[++n] = $0 }
    END {
      printf "["
      for (i = 1; i <= n; i++) {
        printf "%s\"%s\"", (i > 1 ? "," : ""), jesc(arr[i])
      }
      printf "]"
    }
  ' "$_td/favs.txt")
  rm -rf "$_td"

  _eroot=$(vdkv_json_escape "${_root:-/sdcard/Download/VDKeyVault}")
  _ecomp=$(vdkv_json_escape "${_comp:-zstd}")
  _elang=$(vdkv_json_escape "${_lang:-auto}")
  _etheme=$(vdkv_json_escape "${_theme:-auto}")
  _keep="${_keep:-5}"

  printf '{"ok":true,"config":{"schema_version":1,"backup_root":"%s","favorites":%s,"compression":"%s","keep_snapshots":%s,"language":"%s","theme":"%s"},"backup_root":"%s","favorites":%s,"compression":"%s","keep_snapshots":%s,"language":"%s","theme":"%s"}\n' \
    "$_eroot" "$_favs_json" "$_ecomp" "$_keep" "$_elang" "$_etheme" \
    "$_eroot" "$_favs_json" "$_ecomp" "$_keep" "$_elang" "$_etheme"
  return 0
}

config_set() {
  vdkv_storage_ensure_config || {
    vdkv_json_error "config_init_failed" "Unable to initialize config file"
    return 1
  }
  _td=$(vdkv_mktemp_dir "vdkv_cfgset") || {
    vdkv_json_error "tmp_failed" "Unable to create temp directory"
    return 1
  }
  vdkv_config_dump_kv > "$_td/kv.txt"
  _root=$(awk -F= '$1=="BACKUP_ROOT"{sub(/^BACKUP_ROOT=/,""); print; exit}' "$_td/kv.txt")
  _comp=$(awk -F= '$1=="COMPRESSION"{sub(/^COMPRESSION=/,""); print; exit}' "$_td/kv.txt")
  _keep=$(awk -F= '$1=="KEEP_SNAPSHOTS"{sub(/^KEEP_SNAPSHOTS=/,""); print; exit}' "$_td/kv.txt")
  _lang=$(awk -F= '$1=="LANGUAGE"{sub(/^LANGUAGE=/,""); print; exit}' "$_td/kv.txt")
  _theme=$(awk -F= '$1=="THEME"{sub(/^THEME=/,""); print; exit}' "$_td/kv.txt")
  awk -F= '$1=="FAVORITE"{sub(/^FAVORITE=/,""); print}' "$_td/kv.txt" > "$_td/favs.txt"

  # Support simple 2-arg form: config-set <key> <value>
  if [ "$#" -eq 2 ]; then
    case "$1" in
      backup_root|compression|keep_snapshots|language|theme|add_favorite|remove_favorite)
        _k="$1"; _v="$2"
        case "$_k" in
          backup_root)     set -- --backup-root "$_v" ;;
          compression)     set -- --compression "$_v" ;;
          keep_snapshots)  set -- --keep-snapshots "$_v" ;;
          language)        set -- --language "$_v" ;;
          theme)           set -- --theme "$_v" ;;
          add_favorite)    set -- --add-favorite "$_v" ;;
          remove_favorite) set -- --remove-favorite "$_v" ;;
        esac
        ;;
    esac
  fi

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json-file)
        shift
        _jf="${1:-}"
        if [ -z "$_jf" ] || [ ! -r "$_jf" ]; then
          rm -rf "$_td"
          vdkv_json_error "invalid_json_file" "JSON file not readable"
          return 1
        fi
        # Parse known fields from JSON file
        _parsed=$(awk '
          function unesc(s) { gsub(/\\"/,"\"",s); gsub(/\\\//,"/",s); gsub(/\\\\/,"\\",s); return s }
          function estr(t, k,   p, r, i, c, e, o) {
            p = "\"" k "\"[ \t\r\n]*:[ \t\r\n]*\""
            if (!match(t, p)) return "__UNSET__"
            r = substr(t, RSTART + RLENGTH); o = ""; e = 0
            for (i = 1; i <= length(r); i++) {
              c = substr(r, i, 1)
              if (e) { o = o "\\" c; e = 0; continue }
              if (c == "\\") { e = 1; continue }
              if (c == "\"") break
              o = o c
            }
            return unesc(o)
          }
          function eint(t, k,   p, r) {
            p = "\"" k "\"[ \t\r\n]*:[ \t\r\n]*[0-9]+"
            if (!match(t, p)) return "__UNSET__"
            r = substr(t, RSTART, RLENGTH); sub(/^[^:]*:[ \t\r\n]*/, "", r); return r
          }
          { buf = buf $0 "\n" }
          END {
            print "BACKUP_ROOT=" estr(buf, "backup_root")
            print "COMPRESSION=" estr(buf, "compression")
            print "KEEP_SNAPSHOTS=" eint(buf, "keep_snapshots")
            print "LANGUAGE=" estr(buf, "language")
            print "THEME=" estr(buf, "theme")
            if (match(buf, /"favorites"[ \t\r\n]*:[ \t\r\n]*\[/)) {
              print "HAS_FAVS=1"
              rest = substr(buf, RSTART + RLENGTH)
              ins = 0; esc = 0; cur = ""
              for (i = 1; i <= length(rest); i++) {
                c = substr(rest, i, 1)
                if (ins) {
                  if (esc) { cur = cur "\\" c; esc = 0; continue }
                  if (c == "\\") { esc = 1; continue }
                  if (c == "\"") { ins = 0; v = unesc(cur); if (v != "") print "FAV=" v; cur = ""; continue }
                  cur = cur c
                } else {
                  if (c == "]") break
                  if (c == "\"") { ins = 1; cur = "" }
                }
              }
            }
          }
        ' "$_jf")
        printf '%s\n' "$_parsed" > "$_td/jkv.txt"
        _v=$(awk -F= '$1=="BACKUP_ROOT"{sub(/^BACKUP_ROOT=/,""); print; exit}' "$_td/jkv.txt")
        if [ "$_v" != "__UNSET__" ] && [ -n "$_v" ]; then
          _root=$(storage_sanitize_path "$_v") || { rm -rf "$_td"; vdkv_json_error "invalid_path" "Invalid backup_root path"; return 1; }
        fi
        _v=$(awk -F= '$1=="COMPRESSION"{sub(/^COMPRESSION=/,""); print; exit}' "$_td/jkv.txt")
        if [ "$_v" != "__UNSET__" ] && [ -n "$_v" ]; then
          case "$_v" in zstd|gzip|none) _comp="$_v" ;; *) rm -rf "$_td"; vdkv_json_error "invalid_compression" "Use zstd, gzip, or none"; return 1 ;; esac
        fi
        _v=$(awk -F= '$1=="KEEP_SNAPSHOTS"{sub(/^KEEP_SNAPSHOTS=/,""); print; exit}' "$_td/jkv.txt")
        if [ "$_v" != "__UNSET__" ] && [ -n "$_v" ]; then
          vdkv_validate_uint "$_v" || { rm -rf "$_td"; vdkv_json_error "invalid_keep_snapshots" "Must be integer"; return 1; }
          _keep="$_v"
        fi
        _v=$(awk -F= '$1=="LANGUAGE"{sub(/^LANGUAGE=/,""); print; exit}' "$_td/jkv.txt")
        if [ "$_v" != "__UNSET__" ] && [ -n "$_v" ]; then
          case "$_v" in auto|en|ar) _lang="$_v" ;; *) rm -rf "$_td"; vdkv_json_error "invalid_language" "Use auto, en, or ar"; return 1 ;; esac
        fi
        _v=$(awk -F= '$1=="THEME"{sub(/^THEME=/,""); print; exit}' "$_td/jkv.txt")
        if [ "$_v" != "__UNSET__" ] && [ -n "$_v" ]; then
          case "$_v" in auto|dark|light) _theme="$_v" ;; *) rm -rf "$_td"; vdkv_json_error "invalid_theme" "Use auto, dark, or light"; return 1 ;; esac
        fi
        if grep -q '^HAS_FAVS=1$' "$_td/jkv.txt" 2>/dev/null; then
          : > "$_td/favs_new.txt"
          awk -F= '$1=="FAV"{sub(/^FAV=/,""); print}' "$_td/jkv.txt" | while IFS= read -r _fp; do
            _sfp=$(storage_sanitize_path "$_fp") || continue
            printf '%s\n' "$_sfp" >> "$_td/favs_new.txt"
          done
          mv -f "$_td/favs_new.txt" "$_td/favs.txt"
        fi
        ;;
      --backup-root)
        shift
        _root=$(storage_sanitize_path "${1:-}") || {
          rm -rf "$_td"
          vdkv_json_error "invalid_path" "Invalid backup_root path"
          return 1
        }
        ;;
      --compression)
        shift
        case "${1:-}" in
          zstd|gzip|none) _comp="$1" ;;
          *)
            rm -rf "$_td"
            vdkv_json_error "invalid_compression" "Compression must be zstd, gzip, or none"
            return 1
            ;;
        esac
        ;;
      --keep-snapshots)
        shift
        if ! vdkv_validate_uint "${1:-}" || [ "${1:-0}" -gt 999 ]; then
          rm -rf "$_td"
          vdkv_json_error "invalid_keep_snapshots" "keep_snapshots must be 0..999"
          return 1
        fi
        _keep="$1"
        ;;
      --language)
        shift
        case "${1:-}" in
          auto|en|ar) _lang="$1" ;;
          *)
            rm -rf "$_td"
            vdkv_json_error "invalid_language" "Language must be auto, en, or ar"
            return 1
            ;;
        esac
        ;;
      --theme)
        shift
        case "${1:-}" in
          auto|dark|light) _theme="$1" ;;
          *)
            rm -rf "$_td"
            vdkv_json_error "invalid_theme" "Theme must be auto, dark, or light"
            return 1
            ;;
        esac
        ;;
      --add-favorite)
        shift
        _fp=$(storage_sanitize_path "${1:-}") || {
          rm -rf "$_td"
          vdkv_json_error "invalid_path" "Invalid favorite path"
          return 1
        }
        printf '%s\n' "$_fp" >> "$_td/favs.txt"
        ;;
      --remove-favorite)
        shift
        _fp=$(storage_sanitize_path "${1:-}") || {
          rm -rf "$_td"
          vdkv_json_error "invalid_path" "Invalid favorite path"
          return 1
        }
        awk -v drop="$_fp" '$0 != drop { print }' "$_td/favs.txt" > "$_td/favs_rm.txt"
        mv -f "$_td/favs_rm.txt" "$_td/favs.txt"
        ;;
      *)
        rm -rf "$_td"
        vdkv_json_error "unknown_option" "Unknown config-set option: $1"
        return 1
        ;;
    esac
    shift
  done

  if ! vdkv_write_config_atomic "$_root" "$_comp" "$_keep" "$_lang" "$_theme" "$_td/favs.txt"; then
    rm -rf "$_td"
    vdkv_json_error "write_failed" "Unable to save configuration"
    return 1
  fi
  rm -rf "$_td"
  config_get
}

favorites_add() {
  config_set --add-favorite "$1"
}

favorites_remove() {
  config_set --remove-favorite "$1"
}

# --- Fast Format Probing Helpers ----------------------------------------------
# Inspects a single package directory <pkg_dir> and prints: "<vdkv_snaps> <neo_snaps>"
_storage_probe_pkg_dir() {
  _pd="$1"
  _vc=0
  _nc=0
  for _sd in "$_pd"/*; do
    [ -d "$_sd" ] || continue
    _sn="${_sd##*/}"
    case "$_sn" in .*|_*) continue ;; esac
    if [ -f "$_sd/manifest.json" ]; then
      _vc=$((_vc + 1))
      continue
    fi
    if [ -f "$_pd/${_sn}.properties" ] || \
       [ -f "$_sd/data.tar.zst" ] || [ -f "$_sd/data.tar.gz" ] || [ -f "$_sd/data.tar.lz4" ] || [ -f "$_sd/data.tar" ] || \
       [ -f "$_sd/device_protected_files.tar.zst" ] || [ -f "$_sd/device_protected_files.tar.gz" ] || \
       [ -f "$_sd/external_files.tar.zst" ] || [ -f "$_sd/external_files.tar.gz" ] || \
       [ -f "$_sd/media_files.tar.zst" ] || [ -f "$_sd/obb_files.tar.zst" ] || \
       [ -f "$_sd/base.apk" ]; then
      _nc=$((_nc + 1))
      continue
    fi
    # Check inside-dir *.properties
    for _pf in "$_sd"/*.properties; do
      if [ -f "$_pf" ]; then
        _nc=$((_nc + 1))
        break
      fi
    done
  done
  printf '%d %d\n' "$_vc" "$_nc"
}

# Bounded O(1)-capped quick peek on a candidate subdirectory to label it in browse_dir.
# Prints: vdkv | neobackup | mixed | empty
_storage_peek_dir_format() {
  _dir="$1"
  _has_v=0
  _has_n=0
  _checked=0
  for _sub in "$_dir"/*; do
    [ -d "$_sub" ] || continue
    _bn="${_sub##*/}"
    case "$_bn" in .*|LOST.DIR|_omk_vault) continue ;; esac
    # Case A: _dir itself is a pkg dir and _sub is a snapshot dir
    if [ -f "$_sub/manifest.json" ]; then
      _has_v=1
    elif [ -f "$_dir/${_bn}.properties" ] || [ -f "$_sub/data.tar.zst" ] || [ -f "$_sub/data.tar.gz" ] || [ -f "$_sub/base.apk" ]; then
      _has_n=1
    elif vdkv_validate_pkg "$_bn"; then
      # Case B: _dir is a backup root and _sub is a package dir
      _checked=$((_checked + 1))
      for _ss in "$_sub"/*; do
        [ -d "$_ss" ] || continue
        _ssn="${_ss##*/}"
        case "$_ssn" in .*|_*) continue ;; esac
        if [ -f "$_ss/manifest.json" ]; then
          _has_v=1
          break
        elif [ -f "$_sub/${_ssn}.properties" ] || [ -f "$_ss/data.tar.zst" ] || [ -f "$_ss/data.tar.gz" ] || \
             [ -f "$_ss/external_files.tar.zst" ] || [ -f "$_ss/device_protected_files.tar.zst" ] || [ -f "$_ss/base.apk" ]; then
          _has_n=1
          break
        fi
        for _pf in "$_ss"/*.properties; do
          [ -f "$_pf" ] && { _has_n=1; break 2; }
        done
      done
    fi
    if [ "$_has_v" = "1" ] && [ "$_has_n" = "1" ]; then
      printf 'mixed\n'
      return 0
    fi
    [ "$_checked" -ge 16 ] && break
  done
  if [ "$_has_v" = "1" ]; then
    printf 'vdkv\n'
  elif [ "$_has_n" = "1" ]; then
    printf 'neobackup\n'
  else
    printf 'empty\n'
  fi
}

# --- browse_dir <path> --------------------------------------------------------
browse_dir() {
  _req="${1:-}"
  if [ -z "$_req" ]; then
    if [ -d "/sdcard" ]; then
      _req="/sdcard"
    else
      _req=$(storage_get_backup_root)
      [ -d "$_req" ] || _req="/"
    fi
  fi

  _lpath=$(storage_sanitize_path "$_req") || {
    vdkv_json_error "invalid_path" "Path traversal or invalid path rejected"
    return 1
  }
  _parent=$(storage_parent_path "$_lpath")
  _ppath=$(storage_to_phys_path "$_lpath")

  if [ ! -d "$_ppath" ]; then
    printf '{"ok":false,"error":"not_found","path":"%s","parent":"%s","message":"Directory does not exist"}\n' \
      "$(vdkv_json_escape "$_lpath")" "$(vdkv_json_escape "$_parent")"
    return 1
  fi

  # Read-only writability check (never touches user directories)
  _writable="false"
  if [ -w "$_ppath" ]; then
    _writable="true"
  fi

  # 64-bit safe free/total space via df -Pk + awk (avoids mksh 32-bit overflow >2 GiB)
  _df_vals=$(df -Pk "$_ppath" 2>/dev/null | awk 'NR==2 && $4 ~ /^[0-9]+$/ { printf "%.0f %.0f\n", $4 * 1024, $2 * 1024; exit }')
  _free_bytes="${_df_vals%% *}"
  _total_bytes="${_df_vals#* }"
  vdkv_validate_uint "$_free_bytes" || _free_bytes=0
  vdkv_validate_uint "$_total_bytes" || _total_bytes=0

  _td=$(vdkv_mktemp_dir "vdkv_browse") || {
    vdkv_json_error "tmp_failed" "Unable to create temp directory"
    return 1
  }

  vdkv_config_dump_kv > "$_td/kv.txt" 2>/dev/null || true
  _active_root=$(awk -F= '$1=="BACKUP_ROOT"{sub(/^BACKUP_ROOT=/,""); print; exit}' "$_td/kv.txt")
  awk -F= '$1=="FAVORITE"{sub(/^FAVORITE=/,""); print}' "$_td/kv.txt" > "$_td/favs.txt"

  _is_active="false"
  [ "$_lpath" = "$_active_root" ] && _is_active="true"
  _is_fav="false"
  if awk -v p="$_lpath" '$0 == p { f=1; exit } END { exit f ? 0 : 1 }' "$_td/favs.txt" 2>/dev/null; then
    _is_fav="true"
  fi

  _favs_json=$(awk '
    function jesc(s) { gsub(/\\/,"\\\\",s); gsub(/"/,"\\\"",s); gsub(/\r/,"\\r",s); gsub(/\t/,"\\t",s); return s }
    NF > 0 { arr[++n] = $0 }
    END {
      printf "["
      for (i = 1; i <= n; i++) printf "%s\"%s\"", (i>1?",":""), jesc(arr[i])
      printf "]"
    }
  ' "$_td/favs.txt")

  _vdkv_apps=0
  _neo_apps=0
  _snap_total=0
  : > "$_td/subdirs.tsv"

  for _entry in "$_ppath"/*; do
    [ -d "$_entry" ] || continue
    _name="${_entry##*/}"
    # Skip hidden junk and internal metadata folders
    case "$_name" in
      .*|LOST.DIR|_omk_vault|.thumbnails) continue ;;
    esac
    if [ "$_lpath" = "/" ]; then
      _child_lpath="/$_name"
    else
      _child_lpath="$_lpath/$_name"
    fi

    _child_fmt="empty"
    if vdkv_validate_pkg "$_name"; then
      _counts=$(_storage_probe_pkg_dir "$_entry")
      _vc="${_counts%% *}"
      _nc="${_counts#* }"
      if [ "$_vc" -gt 0 ] || [ "$_nc" -gt 0 ]; then
        [ "$_vc" -gt 0 ] && _vdkv_apps=$((_vdkv_apps + 1))
        [ "$_nc" -gt 0 ] && _neo_apps=$((_neo_apps + 1))
        _snap_total=$((_snap_total + _vc + _nc))
        if [ "$_vc" -gt 0 ] && [ "$_nc" -gt 0 ]; then
          _child_fmt="mixed"
        elif [ "$_vc" -gt 0 ]; then
          _child_fmt="vdkv"
        else
          _child_fmt="neobackup"
        fi
      else
        _child_fmt=$(_storage_peek_dir_format "$_entry")
      fi
    else
      _child_fmt=$(_storage_peek_dir_format "$_entry")
    fi

    printf '%s\t%s\t%s\n' "$_name" "$_child_lpath" "$_child_fmt" >> "$_td/subdirs.tsv"
  done

  _det_fmt="empty"
  if [ "$_vdkv_apps" -gt 0 ] && [ "$_neo_apps" -gt 0 ]; then
    _det_fmt="mixed"
  elif [ "$_vdkv_apps" -gt 0 ]; then
    _det_fmt="vdkv"
  elif [ "$_neo_apps" -gt 0 ]; then
    _det_fmt="neobackup"
  fi

  _has_vault="false"
  [ -d "$_ppath/_omk_vault" ] && _has_vault="true"

  _subdirs_json=$(LC_ALL=C sort "$_td/subdirs.tsv" 2>/dev/null | awk -F'\t' '
    function jesc(s) { gsub(/\\/,"\\\\",s); gsub(/"/,"\\\"",s); gsub(/\r/,"\\r",s); gsub(/\t/,"\\t",s); return s }
    BEGIN { printf "[" }
    NF >= 3 {
      if (n > 0) printf ","
      printf "{\"name\":\"%s\",\"path\":\"%s\",\"detected_format\":\"%s\"}", jesc($1), jesc($2), jesc($3)
      n++
    }
    END { printf "]" }
  ')
  rm -rf "$_td"

  printf '{"ok":true,"path":"%s","parent":"%s","writable":%s,"free_bytes":%s,"total_bytes":%s,"detected_format":"%s","vdkv_app_count":%d,"neobackup_app_count":%d,"total_apps":%d,"snapshot_count":%d,"has_omk_vault":%s,"is_favorite":%s,"is_active_root":%s,"favorites":%s,"subdirectories":%s}\n' \
    "$(vdkv_json_escape "$_lpath")" "$(vdkv_json_escape "$_parent")" \
    "$_writable" "$_free_bytes" "$_total_bytes" "$_det_fmt" \
    "$_vdkv_apps" "$_neo_apps" "$((_vdkv_apps + _neo_apps))" "$_snap_total" \
    "$_has_vault" "$_is_fav" "$_is_active" "$_favs_json" "$_subdirs_json"
  return 0
}

# --- Fast File Size Helper (64-bit safe) --------------------------------------
# Sums byte sizes of all regular files (depth 1-2) inside a snapshot dir via ls -ln + awk.
_storage_dir_bytes() {
  _sdir="$1"
  {
    for _f in "$_sdir"/* "$_sdir"/apk/*; do
      [ -f "$_f" ] || continue
      if stat -c %s "$_f" 2>/dev/null; then
        :
      else
        wc -c < "$_f" 2>/dev/null
      fi
    done
  } | awk '{ if ($1 ~ /^[0-9]+$/) sum += $1 } END { printf "%.0f\n", sum + 0 }'
}

# --- scan_backups [root_dir] --------------------------------------------------
# Discovers ALL VD-KeyVault AND Neo Backup apps & multi-snapshots in a single fast pass.
scan_backups() {
  _req="${1:-}"
  if [ -z "$_req" ]; then
    _req=$(storage_get_backup_root)
  fi

  _lroot=$(storage_sanitize_path "$_req") || {
    vdkv_json_error "invalid_path" "Path traversal or invalid backup root rejected"
    return 1
  }
  _proot=$(storage_to_phys_path "$_lroot")

  _has_vault="false"
  [ -d "$_proot/_omk_vault" ] && _has_vault="true"

  if [ ! -d "$_proot" ]; then
    printf '{"ok":true,"root":"%s","exists":false,"detected_format":"empty","has_omk_vault":false,"app_count":0,"snapshot_count":0,"apps":[]}\n' \
      "$(vdkv_json_escape "$_lroot")"
    return 0
  fi

  _td=$(vdkv_mktemp_dir "vdkv_scan") || {
    vdkv_json_error "tmp_failed" "Unable to create temp directory"
    return 1
  }

  # Index file: pkg \t snap_id \t format \t meta_file \t lpath \t flags_csv \t split_cnt \t comp_guess \t calc_bytes
  : > "$_td/index.tsv"

  for _pkg_dir in "$_proot"/*; do
    [ -d "$_pkg_dir" ] || continue
    _pkg="${_pkg_dir##*/}"
    vdkv_validate_pkg "$_pkg" || continue

    for _snap_dir in "$_pkg_dir"/*; do
      [ -d "$_snap_dir" ] || continue
      _sid="${_snap_dir##*/}"
      vdkv_validate_snap_id "$_sid" || continue

      _snap_lpath="$_lroot/$_pkg/$_sid"
      _fmt=""
      _meta=""
      _h_apk=0; _h_data=0; _h_ext=0; _h_de=0; _h_ks=0; _h_acc=0; _h_ssaid=0
      _splits=0
      _comp=""

      if [ -f "$_snap_dir/manifest.json" ]; then
        _fmt="vdkv"
        _meta="$_snap_dir/manifest.json"
        # Detect parts on disk as baseline (manifest.json parts also merged in awk)
        for _a in "$_snap_dir"/apk/*.apk "$_snap_dir"/*.apk; do
          [ -f "$_a" ] || continue
          _h_apk=1
          case "${_a##*/}" in
            base.apk) ;;
            *.apk) _splits=$((_splits + 1)) ;;
          esac
        done
        if [ -f "$_snap_dir/data.tar.zst" ]; then _h_data=1; _comp="zstd"
        elif [ -f "$_snap_dir/data.tar.gz" ]; then _h_data=1; _comp="gzip"
        elif [ -f "$_snap_dir/data.tar" ]; then _h_data=1; _comp="none"
        fi
        if [ -f "$_snap_dir/de.tar.zst" ] || [ -f "$_snap_dir/de.tar.gz" ] || [ -f "$_snap_dir/de.tar" ]; then _h_de=1; fi
        if [ -f "$_snap_dir/ext_data.tar.zst" ] || [ -f "$_snap_dir/ext_data.tar.gz" ] || [ -f "$_snap_dir/ext_data.tar" ] || \
           [ -f "$_snap_dir/ext_obb.tar.zst" ] || [ -f "$_snap_dir/ext_obb.tar.gz" ] || [ -f "$_snap_dir/ext_obb.tar" ]; then _h_ext=1; fi
        if [ -f "$_snap_dir/keystore_rows.sqlite" ] || [ -f "$_snap_dir/keystore.sql" ] || [ -f "$_snap_dir/keystore.json" ] || [ -f "$_snap_dir/omk_keys.sql" ] || [ -f "$_snap_dir/omk_meta.json" ]; then _h_ks=1; fi
        if [ -f "$_snap_dir/accounts.sql" ] || [ -f "$_snap_dir/accounts_meta.json" ] || [ -f "$_snap_dir/accounts.json" ]; then _h_acc=1; fi
        if [ -f "$_snap_dir/ssaid.json" ] || [ -f "$_snap_dir/ssaid.txt" ] || [ -f "$_snap_dir/ssaid.xml" ]; then _h_ssaid=1; fi
      else
        # Check Neo Backup format (sibling <snap_id>.properties, inside *.properties, or Neo archive files)
        if [ -f "$_pkg_dir/${_sid}.properties" ]; then
          _meta="$_pkg_dir/${_sid}.properties"
          _fmt="neobackup"
        else
          for _pf in "$_snap_dir"/*.properties; do
            if [ -f "$_pf" ]; then
              _meta="$_pf"
              _fmt="neobackup"
              break
            fi
          done
        fi

        for _a in "$_snap_dir"/*.apk; do
          [ -f "$_a" ] || continue
          _h_apk=1
          _fmt="neobackup"
          case "${_a##*/}" in
            base.apk) ;;
            *.apk) _splits=$((_splits + 1)) ;;
          esac
        done
        if [ -f "$_snap_dir/data.tar.zst" ]; then _h_data=1; _comp="zstd"; _fmt="neobackup"
        elif [ -f "$_snap_dir/data.tar.gz" ]; then _h_data=1; _comp="gzip"; _fmt="neobackup"
        elif [ -f "$_snap_dir/data.tar.lz4" ]; then _h_data=1; _comp="lz4"; _fmt="neobackup"
        elif [ -f "$_snap_dir/data.tar" ]; then _h_data=1; _comp="none"; _fmt="neobackup"
        fi
        if [ -f "$_snap_dir/device_protected_files.tar.zst" ] || [ -f "$_snap_dir/device_protected_files.tar.gz" ] || \
           [ -f "$_snap_dir/device_protected_files.tar.lz4" ] || [ -f "$_snap_dir/device_protected_files.tar" ]; then
          _h_de=1; _fmt="neobackup"
          [ -z "$_comp" ] && [ -f "$_snap_dir/device_protected_files.tar.zst" ] && _comp="zstd"
        fi
        if [ -f "$_snap_dir/external_files.tar.zst" ] || [ -f "$_snap_dir/external_files.tar.gz" ] || [ -f "$_snap_dir/external_files.tar" ] || \
           [ -f "$_snap_dir/media_files.tar.zst" ] || [ -f "$_snap_dir/media_files.tar.gz" ] || [ -f "$_snap_dir/media_files.tar" ] || \
           [ -f "$_snap_dir/obb_files.tar.zst" ] || [ -f "$_snap_dir/obb_files.tar.gz" ] || [ -f "$_snap_dir/obb_files.tar" ]; then
          _h_ext=1; _fmt="neobackup"
          [ -z "$_comp" ] && [ -f "$_snap_dir/external_files.tar.zst" ] && _comp="zstd"
        fi
      fi

      [ -n "$_fmt" ] || continue
      [ -z "$_comp" ] && _comp="zstd"
      # Only compute disk bytes now if no metadata file carries size_bytes/size
      _cbytes=0
      if [ -z "$_meta" ]; then
        _cbytes=$(_storage_dir_bytes "$_snap_dir")
      fi

      printf '%s\t%s\t%s\t%s\t%s\t%d,%d,%d,%d,%d,%d,%d\t%d\t%s\t%s\n' \
        "$_pkg" "$_sid" "$_fmt" "$_meta" "$_snap_lpath" \
        "$_h_apk" "$_h_data" "$_h_ext" "$_h_de" "$_h_ks" "$_h_acc" "$_h_ssaid" \
        "$_splits" "$_comp" "$_cbytes" >> "$_td/index.tsv"
    done
  done

  # Single-pass POSIX awk parser reads all manifest.json & Neo Backup .properties files
  # and emits sorted, complete JSON with zero per-snapshot subprocess forks!
  LC_ALL=C sort -t '	' -k1,1 -k2,2r "$_td/index.tsv" 2>/dev/null > "$_td/sorted.tsv"

  awk -F'\t' -v lroot="$_lroot" -v has_vault="$_has_vault" '
    function jesc(s) {
      gsub(/\\/, "\\\\", s)
      gsub(/"/, "\\\"", s)
      gsub(/\r/, "\\r", s)
      gsub(/\t/, "\\t", s)
      gsub(/\n/, "\\n", s)
      return s
    }
    function unesc(s) {
      gsub(/\\"/, "\"", s)
      gsub(/\\\//, "/", s)
      gsub(/\\\\/, "\\", s)
      return s
    }
    function read_file(path,    line, out) {
      out = ""
      if (path == "") return ""
      while ((getline line < path) > 0) {
        out = out line "\n"
      }
      close(path)
      return out
    }
    function jstr(txt, key,    pat, rest, i, c, esc, o) {
      pat = "\"" key "\"[ \t\r\n]*:[ \t\r\n]*\""
      if (!match(txt, pat)) return ""
      rest = substr(txt, RSTART + RLENGTH)
      o = ""; esc = 0
      for (i = 1; i <= length(rest); i++) {
        c = substr(rest, i, 1)
        if (esc) { o = o "\\" c; esc = 0; continue }
        if (c == "\\") { esc = 1; continue }
        if (c == "\"") break
        o = o c
      }
      return unesc(o)
    }
    function jnum(txt, key,    pat, rest) {
      pat = "\"" key "\"[ \t\r\n]*:[ \t\r\n]*[0-9]+"
      if (!match(txt, pat)) return ""
      rest = substr(txt, RSTART, RLENGTH)
      sub(/^[^:]*:[ \t\r\n]*/, "", rest)
      return rest
    }
    function kvprop(txt, key,    n, lines, i, ln, klen) {
      klen = length(key)
      n = split(txt, lines, "\n")
      for (i = 1; i <= n; i++) {
        ln = lines[i]
        gsub(/\r/, "", ln)
        if (substr(ln, 1, klen + 1) == key "=") {
          return substr(ln, klen + 2)
        }
      }
      return ""
    }
    function derive_ts(sid,    s) {
      # Convert YYYY-MM-DD-HH-MM-SS... or YYYY-MM-DD_HH-MM-SS... into ISO-like string
      if (sid ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][-_][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/) {
        return substr(sid, 1, 10) "T" substr(sid, 12, 2) ":" substr(sid, 15, 2) ":" substr(sid, 18, 2) "Z"
      }
      return sid
    }
    function derive_label(pkg,    n, segs, seg) {
      n = split(pkg, segs, ".")
      seg = segs[n]
      if (seg == "android" || seg == "app" || seg == "mobile") {
        if (n >= 2) seg = segs[n - 1]
      }
      return toupper(substr(seg, 1, 1)) substr(seg, 2)
    }
    function norm_comp(c) {
      if (c == "zst" || c == "zstd") return "zstd"
      if (c == "gz" || c == "gzip") return "gzip"
      if (c == "lz4") return "lz4"
      if (c == "none" || c == "tar") return "none"
      return (c != "" ? c : "zstd")
    }
    function flush_app(    i, fmts, fstr) {
      if (cur_pkg == "") return
      app_count++
      if (app_count > 1) apps_json = apps_json ","
      fstr = ""
      if (app_has_v) fstr = "\"vdkv\""
      if (app_has_n) fstr = (fstr != "" ? fstr "," : "") "\"neobackup\""
      if (app_label == "") app_label = derive_label(cur_pkg)
      apps_json = apps_json "{\"package\":\"" jesc(cur_pkg) "\"," \
        "\"label\":\"" jesc(app_label) "\"," \
        "\"formats\":[" fstr "]," \
        "\"snapshot_count\":" app_snaps "," \
        "\"latest_timestamp\":\"" jesc(app_latest_ts) "\"," \
        "\"snapshots\":[" app_snaps_json "]}"
    }
    NF >= 9 {
      pkg = $1; sid = $2; fmt = $3; meta = $4; lpath = $5
      split($6, fl, ",")
      h_apk = fl[1] + 0; h_data = fl[2] + 0; h_ext = fl[3] + 0; h_de = fl[4] + 0
      h_ks = fl[5] + 0; h_acc = fl[6] + 0; h_ssaid = fl[7] + 0
      splits = $7 + 0; comp = $8; bytes = $9

      ts = ""; lbl = ""; albl = ""; vname = ""; vcode = "0"; ouid = "0"
      if (meta != "") {
        mtxt = read_file(meta)
        if (fmt == "vdkv") {
          ts = jstr(mtxt, "timestamp")
          lbl = jstr(mtxt, "label")
          albl = jstr(mtxt, "app_label")
          vname = jstr(mtxt, "version_name")
          vc = jnum(mtxt, "version_code"); if (vc != "") vcode = vc
          ou = jnum(mtxt, "old_uid"); if (ou != "") ouid = ou
          mc = jstr(mtxt, "compression"); if (mc != "") comp = mc
          mb = jnum(mtxt, "size_bytes"); if (mb != "") bytes = mb
          ms = jnum(mtxt, "split_count"); if (ms != "") splits = ms + 0
          # Also check manifest parts list
          if (match(mtxt, /"parts"[ \t\r\n]*:[ \t\r\n]*\[[^\]]*\]/)) {
            pblk = substr(mtxt, RSTART, RLENGTH)
            if (index(pblk, "\"apk\"") > 0) h_apk = 1
            if (index(pblk, "\"data\"") > 0) h_data = 1
            if (index(pblk, "\"ext\"") > 0) h_ext = 1
            if (index(pblk, "\"de\"") > 0) h_de = 1
            if (index(pblk, "\"keystore\"") > 0) h_ks = 1
            if (index(pblk, "\"accounts\"") > 0) h_acc = 1
            if (index(pblk, "\"ssaid\"") > 0) h_ssaid = 1
          }
        } else {
          # Neo Backup .properties (JSON v8 or key=value legacy)
          if (index(mtxt, "{") > 0) {
            albl = jstr(mtxt, "packageLabel")
            vname = jstr(mtxt, "versionName")
            vc = jnum(mtxt, "versionCode"); if (vc != "") vcode = vc
            ts = jstr(mtxt, "backupDate")
            mc = jstr(mtxt, "compressionType"); if (mc != "") comp = mc
            mb = jnum(mtxt, "size"); if (mb != "") bytes = mb
          } else {
            albl = kvprop(mtxt, "label")
            if (albl == "") albl = kvprop(mtxt, "packageLabel")
            vname = kvprop(mtxt, "versionName")
            vc = kvprop(mtxt, "versionCode"); if (vc ~ /^[0-9]+$/) vcode = vc
            ts = kvprop(mtxt, "backupDate")
            mc = kvprop(mtxt, "compressionType"); if (mc != "") comp = mc
          }
        }
      }

      if (ts == "") ts = derive_ts(sid)
      comp = norm_comp(comp)
      if (bytes == "" || bytes !~ /^[0-9]+$/) bytes = "0"

      parts_json = ""
      if (h_apk)   parts_json = (parts_json != "" ? parts_json "," : "") "\"apk\""
      if (h_data)  parts_json = (parts_json != "" ? parts_json "," : "") "\"data\""
      if (h_ext)   parts_json = (parts_json != "" ? parts_json "," : "") "\"ext\""
      if (h_de)    parts_json = (parts_json != "" ? parts_json "," : "") "\"de\""
      if (h_ks)    parts_json = (parts_json != "" ? parts_json "," : "") "\"keystore\""
      if (h_acc)   parts_json = (parts_json != "" ? parts_json "," : "") "\"accounts\""
      if (h_ssaid) parts_json = (parts_json != "" ? parts_json "," : "") "\"ssaid\""

      if (pkg != cur_pkg) {
        flush_app()
        cur_pkg = pkg
        app_label = ""
        app_has_v = 0
        app_has_n = 0
        app_snaps = 0
        app_latest_ts = ""
        app_snaps_json = ""
      }

      if (fmt == "vdkv") { app_has_v = 1; root_has_v = 1 }
      else { app_has_n = 1; root_has_n = 1 }
      if (app_label == "" && albl != "") app_label = albl
      if (app_latest_ts == "" || ts > app_latest_ts) app_latest_ts = ts

      snap_obj = "{\"id\":\"" jesc(sid) "\"," \
        "\"package\":\"" jesc(pkg) "\"," \
        "\"format\":\"" fmt "\"," \
        "\"timestamp\":\"" jesc(ts) "\"," \
        "\"label\":\"" jesc(lbl) "\"," \
        "\"app_label\":\"" jesc(albl != "" ? albl : derive_label(pkg)) "\"," \
        "\"version_name\":\"" jesc(vname) "\"," \
        "\"version_code\":" vcode "," \
        "\"old_uid\":" ouid "," \
        "\"compression\":\"" jesc(comp) "\"," \
        "\"size_bytes\":" bytes "," \
        "\"split_count\":" splits "," \
        "\"parts\":[" parts_json "]," \
        "\"has_apk\":" (h_apk ? "true" : "false") "," \
        "\"has_data\":" (h_data ? "true" : "false") "," \
        "\"has_ext\":" (h_ext ? "true" : "false") "," \
        "\"has_de\":" (h_de ? "true" : "false") "," \
        "\"has_keystore\":" (h_ks ? "true" : "false") "," \
        "\"has_accounts\":" (h_acc ? "true" : "false") "," \
        "\"has_ssaid\":" (h_ssaid ? "true" : "false") "," \
        "\"path\":\"" jesc(lpath) "\"}"

      if (app_snaps > 0) app_snaps_json = app_snaps_json ","
      app_snaps_json = app_snaps_json snap_obj
      app_snaps++
      total_snaps++
    }
    END {
      flush_app()
      if (root_has_v && root_has_n) rfmt = "mixed"
      else if (root_has_v) rfmt = "vdkv"
      else if (root_has_n) rfmt = "neobackup"
      else rfmt = "empty"

      printf "{\"ok\":true,\"root\":\"%s\",\"exists\":true,\"detected_format\":\"%s\",\"has_omk_vault\":%s,\"app_count\":%d,\"snapshot_count\":%d,\"apps\":[%s]}\n", \
        jesc(lroot), rfmt, has_vault, app_count + 0, total_snaps + 0, apps_json
    }
  ' "$_td/sorted.tsv"

  rm -rf "$_td"
  return 0
}

# --- CLI Entrypoint -----------------------------------------------------------
vdkv_storage_main() {
  _cmd="${1:-}"
  [ -n "$_cmd" ] && shift
  case "$_cmd" in
    config-get|config_get|get-config)       config_get "$@" ;;
    config-set|config_set|set-config)       config_set "$@" ;;
    backup-root|get-root)                   storage_get_backup_root "$@" ;;
    favorites-add|add-favorite)             favorites_add "$@" ;;
    favorites-remove|remove-favorite)       favorites_remove "$@" ;;
    browse-dir|browse_dir|browse)           browse_dir "$@" ;;
    scan-backups|scan_backups|scan)         scan_backups "$@" ;;
    sanitize-path)
      _sp=$(storage_sanitize_path "${1:-}") || {
        vdkv_json_error "invalid_path" "Invalid or unsafe path"
        return 1
      }
      printf '{"ok":true,"path":"%s"}\n' "$(vdkv_json_escape "$_sp")"
      ;;
    *)
      vdkv_json_error "unknown_command" "Usage: vdkv-storage.sh <config-get|config-set|browse-dir|scan-backups|favorites-add|favorites-remove> [args]"
      return 1
      ;;
  esac
}

if [ "${VDKV_STORAGE_LIB_ONLY:-0}" != "1" ]; then
  case "$(basename -- "$0" 2>/dev/null)" in
    vdkv-storage.sh)
      vdkv_storage_main "$@"
      exit $?
      ;;
  esac
fi
