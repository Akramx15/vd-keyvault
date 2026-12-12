#!/system/bin/sh
# ==============================================================================
#  VD-KeyVault :: Non-Blocking Async Job Runner
#  File: common/vdkv-jobs.sh
#  100% POSIX / Android mksh compatible (zero Python dependency, LF-only).
#  Eliminates KernelSU WebUI freezes by detaching backup/restore workers via
#  setsid/nohup with closed FDs, atomic status.json updates, and live logs.
# ==============================================================================

_vj_self_dir=$(CDPATH= cd -- "$(dirname -- "$0")" 2>/dev/null && pwd)
if [ -z "${VDKV_MODDIR:-}" ]; then
  if [ -n "${MODDIR:-}" ]; then
    VDKV_MODDIR="$MODDIR"
  else
    case "$_vj_self_dir" in
      */common) VDKV_MODDIR="${_vj_self_dir%/common}" ;;
      *)        VDKV_MODDIR="/data/adb/modules/vd_keyvault" ;;
    esac
  fi
fi

# Source storage + backup libraries
if [ -f "$VDKV_MODDIR/common/vdkv-storage.sh" ]; then
  VDKV_STORAGE_LIB_ONLY=1 . "$VDKV_MODDIR/common/vdkv-storage.sh"
elif [ -f "$_vj_self_dir/vdkv-storage.sh" ]; then
  VDKV_STORAGE_LIB_ONLY=1 . "$_vj_self_dir/vdkv-storage.sh"
fi

if [ -f "$VDKV_MODDIR/common/vdkv-backup.sh" ]; then
  VDKV_BACKUP_LIB_ONLY=1 . "$VDKV_MODDIR/common/vdkv-backup.sh"
elif [ -f "$_vj_self_dir/vdkv-backup.sh" ]; then
  VDKV_BACKUP_LIB_ONLY=1 . "$_vj_self_dir/vdkv-backup.sh"
fi

VDKV_JOBS_SCRIPT="${VDKV_JOBS_SCRIPT:-$VDKV_MODDIR/common/vdkv-jobs.sh}"
[ -f "$VDKV_JOBS_SCRIPT" ] || VDKV_JOBS_SCRIPT="$_vj_self_dir/vdkv-jobs.sh"

# --- Validation & Job Helpers -------------------------------------------------
vdkv_validate_job_id() {
  _vjid="$1"
  [ -n "$_vjid" ] || return 1
  case "$_vjid" in
    .|..|.*|*..*|*/*|*\\*) return 1 ;;
    *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]*) return 1 ;;
    *) return 0 ;;
  esac
}

vdkv_jobs_ensure_dir() {
  mkdir -p "$VDKV_JOBS_DIR" 2>/dev/null || return 1
  chmod 0700 "$VDKV_JOBS_DIR" 2>/dev/null || true
  return 0
}

vdkv_job_now_iso() {
  date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "1970-01-01T00:00:00Z"
}

vdkv_job_boot_id() {
  if [ -r /proc/sys/kernel/random/boot_id ]; then
    tr -d '\r\n' < /proc/sys/kernel/random/boot_id 2>/dev/null || echo ""
  else
    echo ""
  fi
}

vdkv_job_gen_id() {
  _ts=$(date -u +%Y%m%d_%H%M%S 2>/dev/null || echo "0")
  _n=1
  while [ "$_n" -le 50 ]; do
    _cand="job_${_ts}_$$_${_n}"
    if [ ! -e "$VDKV_JOBS_DIR/$_cand" ]; then
      printf '%s\n' "$_cand"
      return 0
    fi
    _n=$((_n + 1))
  done
  return 1
}

vdkv_job_read_log_tail() {
  _lf="$1"
  _max_lines="${2:-40}"
  if [ -r "$_lf" ]; then
    tail -n "$_max_lines" "$_lf" 2>/dev/null || true
  fi
}

# Atomically write status.json via tmp+mv so readers never see partial JSON.
vdkv_job_write_status() {
  _jdir="$1"
  _jid="$2"
  _type="$3"
  _state="$4"
  _prog="$5"
  _total="$6"
  _done="$7"
  _cur="$8"
  _reboot="$9"
  shift 9
  _started="$1"
  _err="$2"

  _updated=$(vdkv_job_now_iso)
  vdkv_validate_uint "$_prog" || _prog=0
  [ "$_prog" -gt 100 ] && _prog=100
  vdkv_validate_uint "$_total" || _total=0
  vdkv_validate_uint "$_done" || _done=0
  [ "$_reboot" = "true" ] || _reboot="false"

  _tail_raw=$(vdkv_job_read_log_tail "$_jdir/job.log" 40)
  _tail_esc=$(vdkv_json_escape "$_tail_raw")

  _tmp="$_jdir/status.json.tmp.$$"
  printf '{"ok":true,"job_id":"%s","type":"%s","state":"%s","progress":%d,"total_items":%d,"done_items":%d,"current_item":"%s","needs_reboot":%s,"started_at":"%s","updated_at":"%s","error":"%s","log_tail":"%s"}\n' \
    "$(vdkv_json_escape "$_jid")" \
    "$(vdkv_json_escape "$_type")" \
    "$(vdkv_json_escape "$_state")" \
    "$_prog" "$_total" "$_done" \
    "$(vdkv_json_escape "$_cur")" \
    "$_reboot" \
    "$(vdkv_json_escape "$_started")" \
    "$(vdkv_json_escape "$_updated")" \
    "$(vdkv_json_escape "$_err")" \
    "$_tail_esc" > "$_tmp" || { rm -f "$_tmp"; return 1; }

  mv -f "$_tmp" "$_jdir/status.json" || { rm -f "$_tmp"; return 1; }
  return 0
}

# --- Pure POSIX AWK Payload Parsers (zero jq dependency) ----------------------
# Parses a backup payload JSON file -> emits KEY=VALUE lines + PKG=<pkg> lines.
vdkv_parse_backup_payload() {
  _pf="$1"
  awk '
    function unesc(s) { gsub(/\\"/,"\"",s); gsub(/\\\//,"/",s); gsub(/\\\\/,"\\",s); return s }
    function jstr(t, k,   p, r, i, c, e, o) {
      p = "\"" k "\"[ \t\r\n]*:[ \t\r\n]*\""
      if (!match(t, p)) return ""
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
    function jbool01(t, k, defv,   p, r) {
      p = "\"" k "\"[ \t\r\n]*:[ \t\r\n]*(true|false|1|0|\"1\"|\"0\"|\"true\"|\"false\")"
      if (!match(t, p)) return defv
      r = substr(t, RSTART, RLENGTH)
      sub(/^[^:]*:[ \t\r\n]*/, "", r)
      gsub(/"/, "", r)
      if (r == "true" || r == "1") return "1"
      return "0"
    }
    function jint(t, k, defv,   p, r) {
      p = "\"" k "\"[ \t\r\n]*:[ \t\r\n]*[0-9]+"
      if (!match(t, p)) return defv
      r = substr(t, RSTART, RLENGTH)
      sub(/^[^:]*:[ \t\r\n]*/, "", r)
      return r
    }
    function emit_str_array(t, k,   p, rest, ins, esc, cur, i, c, v, cnt) {
      p = "\"" k "\"[ \t\r\n]*:[ \t\r\n]*\\["
      if (!match(t, p)) return 0
      rest = substr(t, RSTART + RLENGTH)
      ins = 0; esc = 0; cur = ""; cnt = 0
      for (i = 1; i <= length(rest); i++) {
        c = substr(rest, i, 1)
        if (ins) {
          if (esc) { cur = cur "\\" c; esc = 0; continue }
          if (c == "\\") { esc = 1; continue }
          if (c == "\"") {
            ins = 0; v = unesc(cur)
            if (v != "") { print "PKG=" v; cnt++ }
            cur = ""
            continue
          }
          cur = cur c
        } else {
          if (c == "]") break
          if (c == "\"") { ins = 1; cur = "" }
        }
      }
      return cnt
    }
    { buf = buf $0 "\n" }
    END {
      root = jstr(buf, "root")
      if (root == "") root = jstr(buf, "backup_root")
      mode = jstr(buf, "mode"); if (mode == "") mode = "new_snapshot"
      label = jstr(buf, "label")
      comp = jstr(buf, "compression")
      keep = jint(buf, "keep_snapshots", "0")

      print "ROOT=" root
      print "MODE=" mode
      print "LABEL=" label
      print "COMPRESSION=" comp
      print "KEEP_SNAPSHOTS=" keep
      print "APK=" jbool01(buf, "apk", "1")
      print "DATA=" jbool01(buf, "data", "1")
      print "EXT=" jbool01(buf, "ext", "0")
      print "DE=" jbool01(buf, "de", "1")
      print "KEYSTORE=" jbool01(buf, "keystore", "1")
      print "ACCOUNTS=" jbool01(buf, "accounts", "1")
      print "SSAID=" jbool01(buf, "ssaid", "1")

      c = emit_str_array(buf, "packages")
      if (c == 0) c = emit_str_array(buf, "items")
      if (c == 0) {
        sp = jstr(buf, "package")
        if (sp != "") print "PKG=" sp
      }
    }
  ' "$_pf"
}

# Parses a restore payload JSON file -> emits KEY=VALUE lines + ITEM=<pkg>\t<snap_id>\t<root> lines.
vdkv_parse_restore_payload() {
  _pf="$1"
  awk '
    function unesc(s) { gsub(/\\"/,"\"",s); gsub(/\\\//,"/",s); gsub(/\\\\/,"\\",s); return s }
    function jstr(t, k,   p, r, i, c, e, o) {
      p = "\"" k "\"[ \t\r\n]*:[ \t\r\n]*\""
      if (!match(t, p)) return ""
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
    function jbool01(t, k, defv,   p, r) {
      p = "\"" k "\"[ \t\r\n]*:[ \t\r\n]*(true|false|1|0|\"1\"|\"0\"|\"true\"|\"false\")"
      if (!match(t, p)) return defv
      r = substr(t, RSTART, RLENGTH)
      sub(/^[^:]*:[ \t\r\n]*/, "", r)
      gsub(/"/, "", r)
      if (r == "true" || r == "1") return "1"
      return "0"
    }
    { buf = buf $0 "\n" }
    END {
      # Strip items array temporarily when reading top-level options so per-item root does not shadow top root
      top = buf
      items_blk = ""
      if (match(buf, /"items"[ \t\r\n]*:[ \t\r\n]*\[/)) {
        pre = substr(buf, 1, RSTART - 1)
        rest = substr(buf, RSTART + RLENGTH)
        # Find matching "]" respecting strings
        depth = 1; ins = 0; esc = 0; end_i = 0
        for (i = 1; i <= length(rest); i++) {
          c = substr(rest, i, 1)
          if (ins) {
            if (esc) { esc = 0; continue }
            if (c == "\\") { esc = 1; continue }
            if (c == "\"") ins = 0
          } else {
            if (c == "\"") ins = 1
            else if (c == "[") depth++
            else if (c == "]") {
              depth--
              if (depth == 0) { end_i = i; break }
            }
          }
        }
        if (end_i > 0) {
          items_blk = substr(rest, 1, end_i - 1)
          top = pre substr(rest, end_i + 1)
        }
      }

      root = jstr(top, "root")
      if (root == "") root = jstr(top, "backup_root")
      print "ROOT=" root
      print "APK=" jbool01(top, "apk", "1")
      print "DATA=" jbool01(top, "data", "1")
      print "EXT=" jbool01(top, "ext", "1")
      print "DE=" jbool01(top, "de", "1")
      print "KEYSTORE=" jbool01(top, "keystore", "1")
      print "ACCOUNTS=" jbool01(top, "accounts", "1")
      print "SSAID=" jbool01(top, "ssaid", "1")
      print "VERIFY=" jbool01(top, "verify", "1")

      cnt = 0
      if (items_blk != "") {
        r = items_blk
        while (match(r, /\{[^}]*\}/)) {
          obj = substr(r, RSTART, RLENGTH)
          r = substr(r, RSTART + RLENGTH)
          pkg = jstr(obj, "package")
          sid = jstr(obj, "snapshot_id")
          if (sid == "") sid = jstr(obj, "snapshot")
          if (sid == "") sid = jstr(obj, "id")
          ir = jstr(obj, "root")
          if (ir == "") ir = jstr(obj, "backup_root")
          if (ir == "") ir = root
          if (pkg != "" && sid != "") {
            print "ITEM=" pkg "\t" sid "\t" ir
            cnt++
          }
        }
      }
      if (cnt == 0) {
        pkg = jstr(top, "package")
        sid = jstr(top, "snapshot_id")
        if (sid == "") sid = jstr(top, "snapshot")
        if (sid == "") sid = jstr(top, "id")
        if (pkg != "" && sid != "") {
          print "ITEM=" pkg "\t" sid "\t" root
        }
      }
    }
  ' "$_pf"
}

# --- Detached Background Worker Execution -------------------------------------
_vdkv_job_worker() {
  _jid="$1"
  vdkv_validate_job_id "$_jid" || exit 1
  _jdir="$VDKV_JOBS_DIR/$_jid"
  [ -d "$_jdir" ] || exit 1

  # Record actual worker PID (and PGID when started via setsid)
  printf '%s\n' "$$" > "$_jdir/pid"

  _meta_file="$_jdir/meta.env"
  _type="backup"
  _started=$(vdkv_job_now_iso)
  if [ -r "$_meta_file" ]; then
    _type=$(awk -F= '$1=="TYPE"{sub(/^TYPE=/,""); print; exit}' "$_meta_file")
    _st=$(awk -F= '$1=="STARTED_AT"{sub(/^STARTED_AT=/,""); print; exit}' "$_meta_file")
    [ -n "$_st" ] && _started="$_st"
  fi

  _log="$_jdir/job.log"
  _payload="$_jdir/payload.json"
  _done=0
  _total=0
  _failed=0
  _last_err=""
  _needs_reboot="false"
  _cur=""

  _on_cancel_signal() {
    : > "$_jdir/cancel.flag" 2>/dev/null || true
    vdkv_log_msg "$_log" "Job cancelled via termination signal"
    vdkv_job_write_status "$_jdir" "$_jid" "$_type" "cancelled" \
      "$([ "$_total" -gt 0 ] && echo $(( (_done * 100) / _total )) || echo 0)" \
      "$_total" "$_done" "" "$_needs_reboot" "$_started" "cancelled by user"
    rm -f "$_jdir/pid" 2>/dev/null || true
    exit 130
  }
  trap _on_cancel_signal TERM INT HUP

  if [ "$_type" = "backup" ]; then
    vdkv_parse_backup_payload "$_payload" > "$_jdir/parsed.txt"
    _root=$(awk -F= '$1=="ROOT"{sub(/^ROOT=/,""); print; exit}' "$_jdir/parsed.txt")
    _mode=$(awk -F= '$1=="MODE"{sub(/^MODE=/,""); print; exit}' "$_jdir/parsed.txt")
    _label=$(awk -F= '$1=="LABEL"{sub(/^LABEL=/,""); print; exit}' "$_jdir/parsed.txt")
    _comp=$(awk -F= '$1=="COMPRESSION"{sub(/^COMPRESSION=/,""); print; exit}' "$_jdir/parsed.txt")
    _keep=$(awk -F= '$1=="KEEP_SNAPSHOTS"{sub(/^KEEP_SNAPSHOTS=/,""); print; exit}' "$_jdir/parsed.txt")
    _apk=$(awk -F= '$1=="APK"{sub(/^APK=/,""); print; exit}' "$_jdir/parsed.txt")
    _data=$(awk -F= '$1=="DATA"{sub(/^DATA=/,""); print; exit}' "$_jdir/parsed.txt")
    _ext=$(awk -F= '$1=="EXT"{sub(/^EXT=/,""); print; exit}' "$_jdir/parsed.txt")
    _de=$(awk -F= '$1=="DE"{sub(/^DE=/,""); print; exit}' "$_jdir/parsed.txt")
    _ks=$(awk -F= '$1=="KEYSTORE"{sub(/^KEYSTORE=/,""); print; exit}' "$_jdir/parsed.txt")
    _acc=$(awk -F= '$1=="ACCOUNTS"{sub(/^ACCOUNTS=/,""); print; exit}' "$_jdir/parsed.txt")
    _ssaid=$(awk -F= '$1=="SSAID"{sub(/^SSAID=/,""); print; exit}' "$_jdir/parsed.txt")
    awk -F= '$1=="PKG"{sub(/^PKG=/,""); print}' "$_jdir/parsed.txt" > "$_jdir/items.txt"
    _total=$(awk 'NF>0{c++} END{print c+0}' "$_jdir/items.txt")
  else
    vdkv_parse_restore_payload "$_payload" > "$_jdir/parsed.txt"
    _root=$(awk -F= '$1=="ROOT"{sub(/^ROOT=/,""); print; exit}' "$_jdir/parsed.txt")
    _apk=$(awk -F= '$1=="APK"{sub(/^APK=/,""); print; exit}' "$_jdir/parsed.txt")
    _data=$(awk -F= '$1=="DATA"{sub(/^DATA=/,""); print; exit}' "$_jdir/parsed.txt")
    _ext=$(awk -F= '$1=="EXT"{sub(/^EXT=/,""); print; exit}' "$_jdir/parsed.txt")
    _de=$(awk -F= '$1=="DE"{sub(/^DE=/,""); print; exit}' "$_jdir/parsed.txt")
    _ks=$(awk -F= '$1=="KEYSTORE"{sub(/^KEYSTORE=/,""); print; exit}' "$_jdir/parsed.txt")
    _acc=$(awk -F= '$1=="ACCOUNTS"{sub(/^ACCOUNTS=/,""); print; exit}' "$_jdir/parsed.txt")
    _ssaid=$(awk -F= '$1=="SSAID"{sub(/^SSAID=/,""); print; exit}' "$_jdir/parsed.txt")
    _verify=$(awk -F= '$1=="VERIFY"{sub(/^VERIFY=/,""); print; exit}' "$_jdir/parsed.txt")
    awk -F= '$1=="ITEM"{sub(/^ITEM=/,""); print}' "$_jdir/parsed.txt" > "$_jdir/items.txt"
    _total=$(awk 'NF>0{c++} END{print c+0}' "$_jdir/items.txt")
  fi

  vdkv_log_msg "$_log" "Worker started (pid=$$, type=$_type, items=$_total)"
  vdkv_job_write_status "$_jdir" "$_jid" "$_type" "running" 0 "$_total" 0 "" "$_needs_reboot" "$_started" ""

  _cancelled=0
  while IFS= read -r _line; do
    [ -n "$_line" ] || continue
    if [ -f "$_jdir/cancel.flag" ]; then
      _cancelled=1
      break
    fi

    if [ "$_type" = "backup" ]; then
      _cur="$_line"
      _prog=0
      [ "$_total" -gt 0 ] && _prog=$(( (_done * 100) / _total ))
      vdkv_job_write_status "$_jdir" "$_jid" "$_type" "running" "$_prog" "$_total" "$_done" "$_cur" "$_needs_reboot" "$_started" "$_last_err"

      # Build backup_app invocation cleanly
      set -- "$_cur" --mode "${_mode:-new_snapshot}" \
        --apk "${_apk:-1}" --data "${_data:-1}" --ext "${_ext:-0}" --de "${_de:-1}" \
        --keystore "${_ks:-1}" --accounts "${_acc:-1}" --ssaid "${_ssaid:-1}" \
        --keep-snapshots "${_keep:-0}" --log-file "$_log"
      [ -n "$_root" ] && set -- "$@" --root "$_root"
      [ -n "$_label" ] && set -- "$@" --label "$_label"
      [ -n "$_comp" ] && set -- "$@" --compression "$_comp"

      _out=$(backup_app "$@" 2>&1)
      _rc=$?
      if [ "$_rc" -ne 0 ] || ! printf '%s' "$_out" | grep -q '"ok":true'; then
        _failed=$((_failed + 1))
        _last_err="backup failed for $_cur"
        vdkv_log_msg "$_log" "ERROR: backup_app failed for $_cur: $_out"
      fi
    else
      # Restore item: pkg \t snap_id \t item_root
      _ipkg=$(printf '%s' "$_line" | awk -F'\t' '{print $1}')
      _isid=$(printf '%s' "$_line" | awk -F'\t' '{print $2}')
      _iroot=$(printf '%s' "$_line" | awk -F'\t' '{print $3}')
      [ -z "$_iroot" ] && _iroot="$_root"
      _cur="${_ipkg}/${_isid}"

      _prog=0
      [ "$_total" -gt 0 ] && _prog=$(( (_done * 100) / _total ))
      vdkv_job_write_status "$_jdir" "$_jid" "$_type" "running" "$_prog" "$_total" "$_done" "$_cur" "$_needs_reboot" "$_started" "$_last_err"

      set -- "$_ipkg" "$_isid" \
        --apk "${_apk:-1}" --data "${_data:-1}" --ext "${_ext:-1}" --de "${_de:-1}" \
        --keystore "${_ks:-1}" --accounts "${_acc:-1}" --ssaid "${_ssaid:-1}" \
        --verify "${_verify:-1}" --log-file "$_log"
      [ -n "$_iroot" ] && set -- "$@" --root "$_iroot"

      _out=$(restore_app "$@" 2>&1)
      _rc=$?
      case "$_out" in
        *'"needs_reboot":true'*) _needs_reboot="true" ;;
      esac
      if [ "$_rc" -ne 0 ] || ! printf '%s' "$_out" | grep -q '"ok":true'; then
        _failed=$((_failed + 1))
        _last_err="restore failed for $_cur"
        vdkv_log_msg "$_log" "ERROR: restore_app failed for $_cur: $_out"
      fi
    fi

    if [ -f "$_jdir/cancel.flag" ]; then
      _cancelled=1
      break
    fi

    _done=$((_done + 1))
    _prog=100
    [ "$_total" -gt 0 ] && _prog=$(( (_done * 100) / _total ))
    vdkv_job_write_status "$_jdir" "$_jid" "$_type" "running" "$_prog" "$_total" "$_done" "$_cur" "$_needs_reboot" "$_started" "$_last_err"
  done < "$_jdir/items.txt"

  if [ "$_cancelled" = "1" ] || [ -f "$_jdir/cancel.flag" ]; then
    _prog=0
    [ "$_total" -gt 0 ] && _prog=$(( (_done * 100) / _total ))
    vdkv_log_msg "$_log" "Job cancelled (${_done}/${_total} completed)"
    vdkv_job_write_status "$_jdir" "$_jid" "$_type" "cancelled" "$_prog" "$_total" "$_done" "" "$_needs_reboot" "$_started" "cancelled by user"
    rm -f "$_jdir/pid" 2>/dev/null || true
    exit 0
  fi

  if [ "$_failed" -gt 0 ]; then
    vdkv_log_msg "$_log" "Job finished with ${_failed}/${_total} error(s)"
    vdkv_job_write_status "$_jdir" "$_jid" "$_type" "failed" 100 "$_total" "$_done" "" "$_needs_reboot" "$_started" "${_failed}/${_total} item(s) failed: ${_last_err}"
    rm -f "$_jdir/pid" 2>/dev/null || true
    exit 1
  fi

  vdkv_log_msg "$_log" "Job finished successfully (${_done}/${_total}, needs_reboot=$_needs_reboot)"
  vdkv_job_write_status "$_jdir" "$_jid" "$_type" "done" 100 "$_total" "$_done" "" "$_needs_reboot" "$_started" ""
  rm -f "$_jdir/pid" 2>/dev/null || true
  exit 0
}

# --- Public Job Control Functions ---------------------------------------------
_vdkv_job_start_common() {
  _type="$1"
  _payload_file="$2"

  if [ -z "$_payload_file" ] || [ ! -r "$_payload_file" ]; then
    vdkv_json_error "invalid_payload" "Payload JSON file is missing or unreadable"
    return 1
  fi

  vdkv_jobs_ensure_dir || {
    vdkv_json_error "jobs_dir_failed" "Unable to create jobs directory"
    return 1
  }

  # Pre-validate payload before spawning background worker
  _td=$(vdkv_mktemp_dir "vdkv_jobval") || {
    vdkv_json_error "tmp_failed" "Unable to create temp directory"
    return 1
  }

  _total=0
  if [ "$_type" = "backup" ]; then
    vdkv_parse_backup_payload "$_payload_file" > "$_td/parsed.txt"
    _root=$(awk -F= '$1=="ROOT"{sub(/^ROOT=/,""); print; exit}' "$_td/parsed.txt")
    if [ -n "$_root" ] && ! storage_sanitize_path "$_root" >/dev/null 2>&1; then
      rm -rf "$_td"
      vdkv_json_error "invalid_path" "Invalid or unsafe backup root in payload"
      return 1
    fi
    awk -F= '$1=="PKG"{sub(/^PKG=/,""); print}' "$_td/parsed.txt" > "$_td/items.txt"
    _bad_pkg=""
    while IFS= read -r _p; do
      [ -n "$_p" ] || continue
      if ! vdkv_validate_pkg "$_p"; then _bad_pkg="$_p"; break; fi
      _total=$((_total + 1))
    done < "$_td/items.txt"
    if [ -n "$_bad_pkg" ]; then
      rm -rf "$_td"
      vdkv_json_error "invalid_package" "Invalid package name in payload: $_bad_pkg"
      return 1
    fi
  else
    vdkv_parse_restore_payload "$_payload_file" > "$_td/parsed.txt"
    _root=$(awk -F= '$1=="ROOT"{sub(/^ROOT=/,""); print; exit}' "$_td/parsed.txt")
    if [ -n "$_root" ] && ! storage_sanitize_path "$_root" >/dev/null 2>&1; then
      rm -rf "$_td"
      vdkv_json_error "invalid_path" "Invalid or unsafe backup root in payload"
      return 1
    fi
    awk -F= '$1=="ITEM"{sub(/^ITEM=/,""); print}' "$_td/parsed.txt" > "$_td/items.txt"
    _bad_item=""
    while IFS= read -r _it; do
      [ -n "$_it" ] || continue
      _ip=$(printf '%s' "$_it" | awk -F'\t' '{print $1}')
      _is=$(printf '%s' "$_it" | awk -F'\t' '{print $2}')
      _ir=$(printf '%s' "$_it" | awk -F'\t' '{print $3}')
      if ! vdkv_validate_pkg "$_ip" || ! vdkv_validate_snap_id "$_is"; then
        _bad_item="$_ip/$_is"; break
      fi
      if [ -n "$_ir" ] && ! storage_sanitize_path "$_ir" >/dev/null 2>&1; then
        _bad_item="$_ir"; break
      fi
      _total=$((_total + 1))
    done < "$_td/items.txt"
    if [ -n "$_bad_item" ]; then
      rm -rf "$_td"
      vdkv_json_error "invalid_restore_item" "Invalid restore target in payload: $_bad_item"
      return 1
    fi
  fi
  rm -rf "$_td"

  if [ "$_total" -le 0 ]; then
    vdkv_json_error "empty_job" "No valid items specified in payload"
    return 1
  fi

  _jid=$(vdkv_job_gen_id) || {
    vdkv_json_error "job_id_failed" "Unable to allocate job ID"
    return 1
  }
  _jdir="$VDKV_JOBS_DIR/$_jid"
  mkdir -p "$_jdir" || {
    vdkv_json_error "mkdir_failed" "Unable to create job directory"
    return 1
  }
  chmod 0700 "$_jdir" 2>/dev/null || true

  _started=$(vdkv_job_now_iso)
  cp "$_payload_file" "$_jdir/payload.json" || {
    rm -rf "$_jdir"
    vdkv_json_error "payload_copy_failed" "Unable to copy payload JSON"
    return 1
  }
  printf 'TYPE=%s\nSTARTED_AT=%s\n' "$_type" "$_started" > "$_jdir/meta.env"
  vdkv_job_boot_id > "$_jdir/boot_id"
  : > "$_jdir/job.log"
  vdkv_log_msg "$_jdir/job.log" "Queued $_type job $_jid ($_total item(s))"
  vdkv_job_write_status "$_jdir" "$_jid" "$_type" "queued" 0 "$_total" 0 "" "false" "$_started" ""

  # Launch detached worker with ALL stdio closed so ksu.exec returns immediately!
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$VDKV_JOBS_SCRIPT" _worker "$_jid" </dev/null >/dev/null 2>&1 &
  elif command -v nohup >/dev/null 2>&1; then
    nohup sh "$VDKV_JOBS_SCRIPT" _worker "$_jid" </dev/null >/dev/null 2>&1 &
  else
    sh "$VDKV_JOBS_SCRIPT" _worker "$_jid" </dev/null >/dev/null 2>&1 &
  fi
  _wpid=$!
  if [ ! -s "$_jdir/pid" ] && vdkv_validate_uint "$_wpid"; then
    printf '%s\n' "$_wpid" > "$_jdir/pid"
  fi

  cat "$_jdir/status.json"
  return 0
}

job_start_backup() {
  _vdkv_job_start_common "backup" "${1:-}"
}

job_start_restore() {
  _vdkv_job_start_common "restore" "${1:-}"
}

job_status() {
  _jid="${1:-}"
  if ! vdkv_validate_job_id "$_jid"; then
    vdkv_json_error "invalid_job_id" "Invalid or unsafe job ID"
    return 1
  fi
  _jdir="$VDKV_JOBS_DIR/$_jid"
  _st="$_jdir/status.json"
  if [ ! -f "$_st" ]; then
    vdkv_json_error "job_not_found" "Job not found: $_jid"
    return 1
  fi

  # Reconcile crashed/orphaned running worker if PID died unexpectedly
  if grep -q '"state":"running"' "$_st" 2>/dev/null && [ -r "$_jdir/pid" ]; then
    _alive=0
    _cur_boot=$(vdkv_job_boot_id)
    _job_boot=""
    [ -r "$_jdir/boot_id" ] && _job_boot=$(tr -d '\r\n' < "$_jdir/boot_id" 2>/dev/null || echo "")
    _pid=$(tr -dc '0-9' < "$_jdir/pid" 2>/dev/null)
    if [ -n "$_pid" ] && { [ -z "$_cur_boot" ] || [ -z "$_job_boot" ] || [ "$_cur_boot" = "$_job_boot" ]; }; then
      kill -0 "$_pid" 2>/dev/null && _alive=1
    fi
    if [ "$_alive" = "0" ]; then
      # Re-check both status.json and pid file (worker removes pid strictly after writing final status)
      if [ -f "$_jdir/pid" ] && grep -q '"state":"running"' "$_st" 2>/dev/null; then
        _type=$(awk -F= '$1=="TYPE"{sub(/^TYPE=/,""); print; exit}' "$_jdir/meta.env" 2>/dev/null || echo "backup")
        _started=$(awk -F= '$1=="STARTED_AT"{sub(/^STARTED_AT=/,""); print; exit}' "$_jdir/meta.env" 2>/dev/null || vdkv_job_now_iso)
        _total=$(sed -n 's/.*"total_items":\([0-9]*\).*/\1/p' "$_st" 2>/dev/null | head -n 1)
        _done=$(sed -n 's/.*"done_items":\([0-9]*\).*/\1/p' "$_st" 2>/dev/null | head -n 1)
        _prog=$(sed -n 's/.*"progress":\([0-9]*\).*/\1/p' "$_st" 2>/dev/null | head -n 1)
        rm -f "$_jdir/pid" 2>/dev/null || true
        vdkv_log_msg "$_jdir/job.log" "WARN: worker process disappeared unexpectedly"
        vdkv_job_write_status "$_jdir" "$_jid" "$_type" "failed" "${_prog:-0}" "${_total:-0}" "${_done:-0}" "" "false" "$_started" "worker exited unexpectedly"
      fi
    fi
  fi

  # Refresh log_tail dynamically from job.log so UI gets live streaming output
  # Escape inside awk (never pass escaped strings via awk -v which unescapes \n/\").
  _tail_td=$(vdkv_mktemp_dir "vdkv_lt") || { cat "$_st"; return 0; }
  vdkv_job_read_log_tail "$_jdir/job.log" 40 > "$_tail_td/tail.txt"
  awk -v tf="$_tail_td/tail.txt" '
    function jesc_line(s) {
      gsub(/\\/, "\\\\", s)
      gsub(/"/, "\\\"", s)
      gsub(/\r/, "\\r", s)
      gsub(/\t/, "\\t", s)
      return s
    }
    BEGIN {
      lt = ""
      n = 0
      while ((getline tln < tf) > 0) {
        n++
        if (n > 1) lt = lt "\\n"
        lt = lt jesc_line(tln)
      }
      close(tf)
    }
    {
      idx = index($0, "\"log_tail\":\"")
      if (idx > 0) {
        print substr($0, 1, idx - 1) "\"log_tail\":\"" lt "\"}"
      } else {
        print
      }
    }
  ' "$_st"
  rm -rf "$_tail_td"
  return 0
}

job_list() {
  _limit="${1:-30}"
  vdkv_validate_uint "$_limit" || _limit=30
  [ "$_limit" -gt 200 ] && _limit=200

  if [ ! -d "$VDKV_JOBS_DIR" ]; then
    printf '{"ok":true,"count":0,"jobs":[]}\n'
    return 0
  fi

  _td=$(vdkv_mktemp_dir "vdkv_jlist") || {
    vdkv_json_error "tmp_failed" "Unable to create temp directory"
    return 1
  }
  : > "$_td/jids.txt"
  for _jd in "$VDKV_JOBS_DIR"/*; do
    [ -d "$_jd" ] || continue
    [ -f "$_jd/status.json" ] || continue
    _id="${_jd##*/}"
    vdkv_validate_job_id "$_id" || continue
    printf '%s\n' "$_id" >> "$_td/jids.txt"
  done

  _cnt=0
  _out=""
  LC_ALL=C sort -r "$_td/jids.txt" 2>/dev/null > "$_td/sorted.txt"
  while IFS= read -r _id; do
    [ -n "$_id" ] || continue
    [ "$_cnt" -ge "$_limit" ] && break
    _st_json=$(job_status "$_id" 2>/dev/null || true)
    [ -n "$_st_json" ] || continue
    if [ "$_cnt" -gt 0 ]; then
      _out="${_out},${_st_json}"
    else
      _out="${_st_json}"
    fi
    _cnt=$((_cnt + 1))
  done < "$_td/sorted.txt"
  rm -rf "$_td"

  printf '{"ok":true,"count":%d,"jobs":[%s]}\n' "$_cnt" "$_out"
  return 0
}

job_cancel() {
  _jid="${1:-}"
  if ! vdkv_validate_job_id "$_jid"; then
    vdkv_json_error "invalid_job_id" "Invalid or unsafe job ID"
    return 1
  fi
  _jdir="$VDKV_JOBS_DIR/$_jid"
  _st="$_jdir/status.json"
  if [ ! -d "$_jdir" ] || [ ! -f "$_st" ]; then
    vdkv_json_error "job_not_found" "Job not found: $_jid"
    return 1
  fi

  # Signal cooperative cancellation first
  : > "$_jdir/cancel.flag" 2>/dev/null || true

  # Terminate worker process group cleanly (SIGTERM -> short wait -> SIGKILL)
  if [ -r "$_jdir/pid" ]; then
    _pid=$(tr -dc '0-9' < "$_jdir/pid" 2>/dev/null)
    if [ -n "$_pid" ] && [ "$_pid" -gt 1 ] 2>/dev/null; then
      kill -TERM -- "-$_pid" 2>/dev/null || true
      kill -TERM "$_pid" 2>/dev/null || true
      _w=0
      while [ "$_w" -lt 10 ]; do
        kill -0 "$_pid" 2>/dev/null || break
        sleep 1 2>/dev/null || break
        _w=$((_w + 1))
        [ "$_w" -ge 2 ] && break
      done
      if kill -0 "$_pid" 2>/dev/null; then
        kill -KILL -- "-$_pid" 2>/dev/null || true
        kill -KILL "$_pid" 2>/dev/null || true
      fi
    fi
    rm -f "$_jdir/pid" 2>/dev/null || true
  fi

  # Extract existing counters to preserve progress in cancelled state
  _type=$(awk -F= '$1=="TYPE"{sub(/^TYPE=/,""); print; exit}' "$_jdir/meta.env" 2>/dev/null || echo "backup")
  _started=$(awk -F= '$1=="STARTED_AT"{sub(/^STARTED_AT=/,""); print; exit}' "$_jdir/meta.env" 2>/dev/null || vdkv_job_now_iso)
  _total=$(sed -n 's/.*"total_items":\([0-9]*\).*/\1/p' "$_st" 2>/dev/null | head -n 1)
  _done=$(sed -n 's/.*"done_items":\([0-9]*\).*/\1/p' "$_st" 2>/dev/null | head -n 1)
  _prog=$(sed -n 's/.*"progress":\([0-9]*\).*/\1/p' "$_st" 2>/dev/null | head -n 1)
  _reboot="false"
  grep -q '"needs_reboot":true' "$_st" 2>/dev/null && _reboot="true"
  vdkv_validate_uint "$_total" || _total=0
  vdkv_validate_uint "$_done" || _done=0
  vdkv_validate_uint "$_prog" || _prog=0

  vdkv_log_msg "$_jdir/job.log" "Job cancelled by user request"
  vdkv_job_write_status "$_jdir" "$_jid" "$_type" "cancelled" "$_prog" "$_total" "$_done" "" "$_reboot" "$_started" "cancelled by user"
  cat "$_jdir/status.json"
  return 0
}

# --- CLI Entrypoint -----------------------------------------------------------
vdkv_jobs_main() {
  _cmd="${1:-}"
  [ -n "$_cmd" ] && shift
  case "$_cmd" in
    job-start-backup|job_start_backup|start-backup)   job_start_backup "$@" ;;
    job-start-restore|job_start_restore|start-restore) job_start_restore "$@" ;;
    job-status|job_status|status)                     job_status "$@" ;;
    job-list|job_list|list)                           job_list "$@" ;;
    job-cancel|job_cancel|cancel)                     job_cancel "$@" ;;
    _worker)                                          _vdkv_job_worker "$@" ;;
    *)
      vdkv_json_error "unknown_command" "Usage: vdkv-jobs.sh <job-start-backup|job-start-restore|job-status|job-list|job-cancel> [args]"
      return 1
      ;;
  esac
}

if [ "${VDKV_JOBS_LIB_ONLY:-0}" != "1" ]; then
  case "$(basename -- "$0" 2>/dev/null)" in
    vdkv-jobs.sh)
      vdkv_jobs_main "$@"
      exit $?
      ;;
  esac
fi
