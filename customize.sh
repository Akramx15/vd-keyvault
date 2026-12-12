#!/system/bin/sh
# ==============================================================================
#  VD-KeyVault :: Module Installer (customize.sh)
#  Author: Akramx15
#  Credits: upstream VD171/VD-Backup & qwq233/OhMyKeymint
# ==============================================================================

SKIPUNZIP=0
STATE_DIR=/data/adb/vdkv
CONFIG_FILE="$STATE_DIR/config"

ui_print ""
ui_print "  =========================================="
ui_print "   VD-KeyVault v1.0.0 (arm64-v8a)"
ui_print "   Backup + OhMyKeymint KeyVault Manager"
ui_print "   Author: Akramx15"
ui_print "   Credits: VD171/VD-Backup & qwq233/OhMyKeymint"
ui_print "  =========================================="
ui_print ""

# --- 1. Environment & Platform Guards -----------------------------------------
if [ "${BOOTMODE:-false}" != "true" ]; then
  ui_print "! Recovery installation is not supported."
  ui_print "! Flash from KernelSU, APatch, or Magisk Manager."
  abort "! Aborting."
fi

API_LEVEL="${API:-$(getprop ro.build.version.sdk 2>/dev/null)}"
case "$API_LEVEL" in ''|*[!0-9]*) API_LEVEL=0 ;; esac
if [ "$API_LEVEL" -lt 31 ]; then
  ui_print "! Android 12 (API 31) or newer is required (detected API $API_LEVEL)."
  abort "! Aborting."
fi
ui_print "- Android SDK: API $API_LEVEL"

DEV_ABI="$(getprop ro.product.cpu.abi 2>/dev/null)"
case "${ARCH:-$DEV_ABI}" in
  arm64|arm64-v8a|aarch64)
    ui_print "- Architecture: arm64-v8a"
    ;;
  *)
    ui_print "! Unsupported architecture: ARCH=${ARCH:-unknown} ABI=${DEV_ABI:-unknown}"
    ui_print "! VD-KeyVault ships arm64-v8a binaries only."
    abort "! Aborting."
    ;;
esac

# --- 2. Strip Any Upstream VDLU Auto-Updater Artifacts ------------------------
# Guarantees this independent module is NEVER overwritten by upstream VD-Backup.
if [ -e "$MODPATH/vdlu" ] || [ -e "$MODPATH/webroot/vdlu.js" ]; then
  ui_print "- Removing legacy upstream VDLU updater files"
  rm -rf "$MODPATH/vdlu" "$MODPATH/webroot/vdlu.js" "$MODPATH/webroot/vdlu.css" "$MODPATH/webroot/vdlu-i18n" 2>/dev/null
fi
if [ -d "$STATE_DIR/vdlu" ]; then
  rm -rf "$STATE_DIR/vdlu" 2>/dev/null
fi

# --- 3. Flash-Time SHA-256 Integrity Check (when manifest is present) ---------
if [ -f "$MODPATH/SHA256SUMS" ] && command -v sha256sum >/dev/null 2>&1; then
  ui_print "- Verifying module integrity (SHA256SUMS)"
  _checked=0
  while IFS= read -r _line || [ -n "$_line" ]; do
    case "$_line" in ''|'#'*) continue ;; esac
    _exp="${_line%% *}"
    _rel="${_line#* }"
    _rel="${_rel# }"
    _rel="${_rel#\*}"
    case "$_rel" in ''|*..*|/*) abort "! Invalid path in SHA256SUMS: $_rel" ;; esac
    if [ ! -f "$MODPATH/$_rel" ]; then
      abort "! Integrity check failed: missing $_rel"
    fi
    _raw="$(sha256sum "$MODPATH/$_rel" 2>/dev/null)"
    _got="${_raw%% *}"
    if [ "$_got" != "$_exp" ]; then
      abort "! Integrity check failed: SHA-256 mismatch on $_rel"
    fi
    _checked=$((_checked + 1))
  done < "$MODPATH/SHA256SUMS"
  ui_print "- Verified $_checked files"
fi

# --- 4. Permissions on Module Tree, Binaries & Scripts ------------------------
ui_print "- Setting file permissions"
if command -v set_perm_recursive >/dev/null 2>&1; then
  set_perm_recursive "$MODPATH" 0 0 0755 0644
else
  find "$MODPATH" -type d -exec chmod 0755 {} + 2>/dev/null
  find "$MODPATH" -type f -exec chmod 0644 {} + 2>/dev/null
fi

_make_exec() {
  [ -f "$1" ] || return 0
  if command -v set_perm >/dev/null 2>&1; then
    set_perm "$1" 0 0 0755
  else
    chmod 0755 "$1" 2>/dev/null
  fi
}

_make_exec "$MODPATH/service.sh"
_make_exec "$MODPATH/uninstall.sh"

for _sh in "$MODPATH"/common/*.sh; do
  _make_exec "$_sh"
done

for _bin in "$MODPATH"/bin/arm64-v8a/* "$MODPATH"/bin/arm64-v8a/lib/*; do
  [ -f "$_bin" ] || continue
  case "${_bin##*/}" in
    *.json|*.txt|*.sha256) continue ;;
  esac
  _make_exec "$_bin"
done

# --- 5. Persistent Runtime State & Default Configuration ----------------------
ui_print "- Preparing state directory ($STATE_DIR)"
mkdir -p "$STATE_DIR/jobs" "$STATE_DIR/staging" "$STATE_DIR/logs" "$STATE_DIR/cache"
chmod 0700 "$STATE_DIR" "$STATE_DIR/jobs" "$STATE_DIR/staging" "$STATE_DIR/logs" "$STATE_DIR/cache"

if [ ! -f "$CONFIG_FILE" ]; then
  ui_print "- Creating default config ($CONFIG_FILE)"
  cat > "$CONFIG_FILE" <<'EOF'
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
  chmod 0600 "$CONFIG_FILE"
else
  ui_print "- Preserving existing config ($CONFIG_FILE)"
fi

# --- 6. Companion Ecosystem Detection (Informational Only) --------------------
ui_print "- Checking companion modules:"

if [ -d /data/adb/modules/oh_my_keymint ] || [ -d /data/misc/keystore/omk ]; then
  ui_print "  [OK] OhMyKeymint detected"
else
  ui_print "  [INFO] OhMyKeymint not detected (install qwq233/OhMyKeymint for portable keystore)"
fi

if /system/bin/env -u LD_LIBRARY_PATH -u LD_PRELOAD PATH=/system/bin:/system_ext/bin:/vendor/bin:/product/bin \
   /system/bin/pm path com.akram.portablekeystore >/dev/null 2>&1; then
  ui_print "  [OK] PortableKeystore Vector module installed"
else
  ui_print "  [INFO] PortableKeystore not installed yet (APK bundled in extras/PortableKeystore.apk)"
fi

if [ -x /data/adb/lspd/cli ]; then
  ui_print "  [OK] Vector/LSPosed CLI detected (/data/adb/lspd/cli)"
else
  ui_print "  [INFO] Vector/LSPosed CLI not detected (auto-scope sync will activate when installed)"
fi

ui_print ""
ui_print "- Installation complete. Reboot and open VD-KeyVault WebUI from your root manager."
ui_print ""
