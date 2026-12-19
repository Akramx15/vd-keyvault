/* ==========================================================================
   VD-KeyVault :: Zero-Hang KernelSU WebUI API Bridge & Interactive Preview Mock
   ========================================================================== */
(function (global) {
  'use strict';

  var MOD_CTL = '/data/adb/modules/vd_keyvault/common/vdkv-ctl.sh';

  function hasKsuExec() {
    return !!(
      (global.ksu && typeof global.ksu.exec === 'function') ||
      (global.kernelsu && typeof global.kernelsu.exec === 'function')
    );
  }

  function shQuote(str) {
    return "'" + String(str == null ? '' : str).replace(/'/g, "'\\''") + "'";
  }

  function b64EncodeUtf8(str) {
    var bytes = new TextEncoder().encode(String(str));
    var bin = '';
    for (var i = 0; i < bytes.length; i++) {
      bin += String.fromCharCode(bytes[i]);
    }
    return btoa(bin);
  }

  function parseJsonOutput(raw) {
    var text = String(raw == null ? '' : raw).trim();
    if (!text) return { ok: false, error: 'empty_response' };
    try {
      return JSON.parse(text);
    } catch (_) {
      // Defensive: recover last JSON object line if shell printed a stray notice
      var lines = text.split(/\r?\n/);
      for (var i = lines.length - 1; i >= 0; i--) {
        var line = lines[i].trim();
        if (line.startsWith('{') && line.endsWith('}')) {
          try {
            return JSON.parse(line);
          } catch (_e2) {}
        }
      }
      return { ok: false, error: 'invalid_json', raw: text.slice(0, 400) };
    }
  }

  /* ------------------------------------------------------------------------
     Serial Queue + Timeout Watchdog + Request Coalescing (Eliminates RC-1/RC-6)
     ------------------------------------------------------------------------ */
  var execQueue = [];
  var execBusy = false;
  var inflightByKey = Object.create(null);
  var cbCounter = 0;

  function runRawExec(cmd, timeoutMs) {
    return new Promise(function (resolve, reject) {
      var settled = false;
      var timer = setTimeout(function () {
        if (settled) return;
        settled = true;
        reject(new Error('Shell command timed out after ' + timeoutMs + 'ms'));
      }, timeoutMs);

      function finishOk(stdout, stderr, errno) {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (errno && Number(errno) !== 0 && !String(stdout || '').trim()) {
          reject(new Error(String(stderr || ('exit ' + errno)).trim()));
          return;
        }
        resolve({ stdout: String(stdout || ''), stderr: String(stderr || ''), errno: Number(errno || 0) });
      }

      function finishErr(err) {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        reject(err instanceof Error ? err : new Error(String(err)));
      }

      try {
        if (global.ksu && typeof global.ksu.exec === 'function') {
          cbCounter += 1;
          var cbName = '__vdkv_cb_' + Date.now() + '_' + cbCounter;
          global[cbName] = function (errno, stdout, stderr) {
            try {
              delete global[cbName];
            } catch (_) {
              global[cbName] = undefined;
            }
            if (settled) return; // Late arrival after timeout: safely ignored
            finishOk(stdout, stderr, errno);
          };
          // Replace timed-out callback with a no-op stub to avoid ReferenceError on late arrival
          var origTimer = timer;
          clearTimeout(origTimer);
          timer = setTimeout(function () {
            if (settled) return;
            settled = true;
            global[cbName] = function () {
              try { delete global[cbName]; } catch (_) {}
            };
            reject(new Error('KernelSU exec timed out after ' + timeoutMs + 'ms'));
          }, timeoutMs);

          global.ksu.exec(cmd, '{}', cbName);
          return;
        }

        if (global.kernelsu && typeof global.kernelsu.exec === 'function') {
          Promise.resolve(global.kernelsu.exec(cmd, {})).then(
            function (res) {
              if (res && typeof res === 'object') {
                finishOk(res.stdout, res.stderr, res.errno);
              } else {
                finishOk(res, '', 0);
              }
            },
            finishErr
          );
          return;
        }

        finishErr(new Error('No KernelSU WebUI bridge available'));
      } catch (ex) {
        finishErr(ex);
      }
    });
  }

  function drainQueue() {
    if (execBusy || execQueue.length === 0) return;
    execBusy = true;
    var item = execQueue.shift();
    runRawExec(item.cmd, item.timeoutMs).then(
      function (res) {
        execBusy = false;
        item.resolve(res);
        drainQueue();
      },
      function (err) {
        execBusy = false;
        item.reject(err);
        drainQueue();
      }
    );
  }

  function execCtl(action, args, opts) {
    opts = opts || {};
    var timeoutMs = opts.timeoutMs || 15000;
    var priority = !!opts.priority;
    var coalesceKey = opts.coalesceKey || null;

    if (coalesceKey && inflightByKey[coalesceKey]) {
      return inflightByKey[coalesceKey];
    }

    var parts = ['sh', shQuote(MOD_CTL), shQuote(action)];
    if (Array.isArray(args)) {
      for (var i = 0; i < args.length; i++) {
        parts.push(shQuote(args[i]));
      }
    }
    var cmd = parts.join(' ');

    var promise = new Promise(function (resolve, reject) {
      var task = {
        cmd: cmd,
        timeoutMs: timeoutMs,
        resolve: function (res) {
          resolve(parseJsonOutput(res.stdout));
        },
        reject: reject
      };
      if (priority) {
        execQueue.unshift(task);
      } else {
        execQueue.push(task);
      }
      drainQueue();
    });

    if (coalesceKey) {
      inflightByKey[coalesceKey] = promise;
      var clear = function () {
        if (inflightByKey[coalesceKey] === promise) {
          delete inflightByKey[coalesceKey];
        }
      };
      promise.then(clear, clear);
    }

    return promise;
  }

  /* ------------------------------------------------------------------------
     Browser Preview / Demo Mock Backend (when window.ksu is absent)
     ------------------------------------------------------------------------ */
  function createMockBackend() {
    var PROTECTED_GMS = ['com.google.android.gms', 'com.google.android.gsf', 'com.android.vending'];

    var state = {
      config: {
        schema_version: 1,
        backup_root: '/sdcard/Download/VDKeyVault',
        favorites: ['/sdcard/Download/VDKeyVault', '/sdcard/Download/Hf'],
        compression: 'zstd',
        keep_snapshots: 5,
        language: 'auto',
        theme: 'auto'
      },
      pending_reboot: false,
      omk: {
        omk_installed: true,
        omk_version: 'v1.3.0-7742865',
        config_exists: true,
        injector_exists: true,
        keybox_exists: true,
        keymaster_db_exists: true,
        keymint_dat_exists: true,
        keymint_daemon_running: true,
        injector_daemon_running: true,
        keystore2_injected: true,
        crash_count: 0,
        vector_cli_available: true,
        vector_module_installed: true,
        vector_module_enabled: true
      },
      apps: [
        {
          package: 'app.baly.passenger',
          label: 'Baly Passenger',
          uid: 10284,
          is_system: false,
          in_omk: true,
          in_vector: true,
          omk_keys: 3,
          hw_keys: 0,
          accounts: 1,
          ssaid: '9f3c2d8a71b40e52',
          readiness: 'ready',
          version_name: '5.14.2',
          omk_key_details: [
            { id: 401881221, alias: 'baly_session_aes', algorithm: 'AES', key_size: 256, super_encrypted: false, blob_count: 1 },
            { id: 401881229, alias: 'baly_device_ec_auth', algorithm: 'EC', key_size: 256, super_encrypted: false, blob_count: 2 },
            { id: 401881244, alias: 'androidx_security_master', algorithm: 'AES', key_size: 256, super_encrypted: false, blob_count: 1 }
          ]
        },
        {
          package: 'com.whatsapp',
          label: 'WhatsApp',
          uid: 10212,
          is_system: false,
          in_omk: true,
          in_vector: true,
          omk_keys: 2,
          hw_keys: 0,
          accounts: 1,
          ssaid: '4e12ac0988df3a19',
          readiness: 'ready',
          version_name: '2.26.24.78',
          omk_key_details: [
            { id: 512009111, alias: 'wa_keystore_v2', algorithm: 'AES', key_size: 256, super_encrypted: false, blob_count: 1 },
            { id: 512009145, alias: 'wa_identity_hmac', algorithm: 'HMAC', key_size: 256, super_encrypted: false, blob_count: 1 }
          ]
        },
        {
          package: 'org.telegram.messenger',
          label: 'Telegram',
          uid: 10219,
          is_system: false,
          in_omk: true,
          in_vector: true,
          omk_keys: 1,
          hw_keys: 2,
          accounts: 1,
          ssaid: 'b1920e4471c002aa',
          readiness: 'needs_regen',
          version_name: '12.4.1',
          omk_key_details: [
            { id: 620118001, alias: 'tg_passcode_key', algorithm: 'AES', key_size: 256, super_encrypted: false, blob_count: 1 }
          ]
        },
        {
          package: 'com.bank.alrajhi',
          label: 'Al Rajhi Mobile',
          uid: 10305,
          is_system: false,
          in_omk: true,
          in_vector: true,
          omk_keys: 4,
          hw_keys: 0,
          accounts: 0,
          ssaid: '71fa3390e841c02b',
          readiness: 'ready',
          version_name: '9.8.0',
          omk_key_details: [
            { id: 700192001, alias: 'bank_pin_rsa', algorithm: 'RSA', key_size: 2048, super_encrypted: false, blob_count: 2 },
            { id: 700192009, alias: 'bank_device_ecdsa', algorithm: 'EC', key_size: 256, super_encrypted: false, blob_count: 2 },
            { id: 700192014, alias: 'bank_token_aes', algorithm: 'AES', key_size: 256, super_encrypted: false, blob_count: 1 },
            { id: 700192020, alias: 'bank_hmac_guard', algorithm: 'HMAC', key_size: 256, super_encrypted: false, blob_count: 1 }
          ]
        },
        {
          package: 'com.fib.iraq',
          label: 'First Iraqi Bank',
          uid: 10311,
          is_system: false,
          in_omk: true,
          in_vector: true,
          omk_keys: 2,
          hw_keys: 0,
          accounts: 0,
          ssaid: '18ce4a90dd12f08e',
          readiness: 'ready',
          version_name: '4.11.3',
          omk_key_details: [
            { id: 711902001, alias: 'fib_secure_storage', algorithm: 'AES', key_size: 256, super_encrypted: false, blob_count: 1 },
            { id: 711902004, alias: 'fib_ec_device_key', algorithm: 'EC', key_size: 256, super_encrypted: false, blob_count: 2 }
          ]
        },
        {
          package: 'org.thoughtcrime.securesms',
          label: 'Signal',
          uid: 10248,
          is_system: false,
          in_omk: true,
          in_vector: false,
          omk_keys: 2,
          hw_keys: 0,
          accounts: 1,
          ssaid: '33d9a8120c7742e1',
          readiness: 'ready',
          version_name: '7.42.0',
          omk_key_details: [
            { id: 810401001, alias: 'SignalSecret', algorithm: 'AES', key_size: 256, super_encrypted: false, blob_count: 1 },
            { id: 810401002, alias: 'SignalDbKey', algorithm: 'AES', key_size: 256, super_encrypted: false, blob_count: 1 }
          ]
        },
        {
          package: 'com.qi.superqi',
          label: 'SuperQi',
          uid: 10322,
          is_system: false,
          in_omk: false,
          in_vector: false,
          omk_keys: 0,
          hw_keys: 3,
          accounts: 0,
          ssaid: '60ac129044fa8932',
          readiness: 'not_in_omk',
          version_name: '3.22.1',
          omk_key_details: []
        },
        {
          package: 'com.instagram.android',
          label: 'Instagram',
          uid: 10256,
          is_system: false,
          in_omk: false,
          in_vector: false,
          omk_keys: 0,
          hw_keys: 1,
          accounts: 1,
          ssaid: '55ab1102fe84a772',
          readiness: 'not_in_omk',
          version_name: '364.0.0',
          omk_key_details: []
        },
        {
          package: 'com.discord',
          label: 'Discord',
          uid: 10261,
          is_system: false,
          in_omk: false,
          in_vector: false,
          omk_keys: 0,
          hw_keys: 1,
          accounts: 0,
          ssaid: '8910cd22aa701e94',
          readiness: 'not_in_omk',
          version_name: '268.14',
          omk_key_details: []
        },
        {
          package: 'com.spotify.music',
          label: 'Spotify',
          uid: 10270,
          is_system: false,
          in_omk: false,
          in_vector: false,
          omk_keys: 0,
          hw_keys: 0,
          accounts: 0,
          ssaid: '201f98ab1120ce45',
          readiness: 'not_in_omk',
          version_name: '9.0.18',
          omk_key_details: []
        },
        {
          package: 'com.termux',
          label: 'Termux',
          uid: 10291,
          is_system: false,
          in_omk: false,
          in_vector: false,
          omk_keys: 0,
          hw_keys: 0,
          accounts: 0,
          ssaid: 'a01244fe78bc1109',
          readiness: 'not_in_omk',
          version_name: '0.118.1',
          omk_key_details: []
        },
        {
          package: 'com.zaincash.wallet',
          label: 'ZainCash Iraq',
          uid: 10334,
          is_system: false,
          in_omk: false,
          in_vector: false,
          omk_keys: 0,
          hw_keys: 2,
          accounts: 0,
          ssaid: '4498dc120a11ff3e',
          readiness: 'not_in_omk',
          version_name: '6.2.4',
          omk_key_details: []
        },
        {
          package: 'com.google.android.gms',
          label: 'Google Play services',
          uid: 10118,
          is_system: true,
          in_omk: false,
          in_vector: false,
          omk_keys: 0,
          hw_keys: 6,
          accounts: 2,
          ssaid: '01aa22bb33cc44dd',
          readiness: 'not_in_omk',
          version_name: '26.44.32',
          omk_key_details: []
        },
        {
          package: 'com.google.android.gsf',
          label: 'Google Services Framework',
          uid: 10118,
          is_system: true,
          in_omk: false,
          in_vector: false,
          omk_keys: 0,
          hw_keys: 0,
          accounts: 0,
          ssaid: '01aa22bb33cc44de',
          readiness: 'not_in_omk',
          version_name: '17',
          omk_key_details: []
        },
        {
          package: 'com.android.vending',
          label: 'Google Play Store',
          uid: 10124,
          is_system: true,
          in_omk: false,
          in_vector: false,
          omk_keys: 0,
          hw_keys: 2,
          accounts: 0,
          ssaid: '01aa22bb33cc44df',
          readiness: 'not_in_omk',
          version_name: '44.5.18',
          omk_key_details: []
        },
        {
          package: 'com.android.settings',
          label: 'Settings',
          uid: 1000,
          is_system: true,
          in_omk: false,
          in_vector: false,
          omk_keys: 0,
          hw_keys: 0,
          accounts: 0,
          ssaid: null,
          readiness: 'not_in_omk',
          version_name: '17',
          omk_key_details: []
        }
      ],
      backupsByRoot: {
        '/sdcard/Download/VDKeyVault': {
          has_omk_vault: true,
          snapshots: [
            {
              id: '2026-12-12_21-40-00_pre-evox-flash',
              package: 'app.baly.passenger',
              format: 'vdkv',
              timestamp: '2026-12-12T21:40:00Z',
              label: 'pre-evox-flash',
              app_label: 'Baly Passenger',
              version_name: '5.14.2',
              version_code: '51402',
              old_uid: 10284,
              compression: 'zstd',
              size_bytes: 58420112,
              split_count: 4,
              parts: ['apk', 'data', 'de', 'keystore', 'accounts', 'ssaid'],
              has_apk: true, has_data: true, has_ext: false, has_de: true, has_keystore: true, has_accounts: true, has_ssaid: true
            },
            {
              id: '2026-12-09_14-15-22_weekly',
              package: 'app.baly.passenger',
              format: 'vdkv',
              timestamp: '2026-12-09T14:15:22Z',
              label: 'weekly',
              app_label: 'Baly Passenger',
              version_name: '5.14.0',
              version_code: '51400',
              old_uid: 10284,
              compression: 'zstd',
              size_bytes: 56104800,
              split_count: 4,
              parts: ['apk', 'data', 'keystore', 'accounts', 'ssaid'],
              has_apk: true, has_data: true, has_ext: false, has_de: false, has_keystore: true, has_accounts: true, has_ssaid: true
            },
            {
              id: '2026-12-12_21-42-10_pre-evox-flash',
              package: 'com.bank.alrajhi',
              format: 'vdkv',
              timestamp: '2026-12-12T21:42:10Z',
              label: 'pre-evox-flash',
              app_label: 'Al Rajhi Mobile',
              version_name: '9.8.0',
              version_code: '90800',
              old_uid: 10305,
              compression: 'zstd',
              size_bytes: 112840010,
              split_count: 5,
              parts: ['apk', 'data', 'de', 'keystore', 'ssaid'],
              has_apk: true, has_data: true, has_ext: false, has_de: true, has_keystore: true, has_accounts: false, has_ssaid: true
            },
            {
              id: '2026-12-11_19-05-00',
              package: 'com.whatsapp',
              format: 'vdkv',
              timestamp: '2026-12-11T19:05:00Z',
              label: '',
              app_label: 'WhatsApp',
              version_name: '2.26.24.78',
              version_code: '262478',
              old_uid: 10212,
              compression: 'zstd',
              size_bytes: 284900120,
              split_count: 3,
              parts: ['apk', 'data', 'ext', 'de', 'keystore', 'accounts', 'ssaid'],
              has_apk: true, has_data: true, has_ext: true, has_de: true, has_keystore: true, has_accounts: true, has_ssaid: true
            },
            {
              id: '2026-12-12_18-10-44',
              package: 'com.fib.iraq',
              format: 'vdkv',
              timestamp: '2026-12-12T18:10:44Z',
              label: '',
              app_label: 'First Iraqi Bank',
              version_name: '4.11.3',
              version_code: '41103',
              old_uid: 10311,
              compression: 'zstd',
              size_bytes: 74190200,
              split_count: 3,
              parts: ['apk', 'data', 'keystore', 'ssaid'],
              has_apk: true, has_data: true, has_ext: false, has_de: false, has_keystore: true, has_accounts: false, has_ssaid: true
            }
          ]
        },
        '/sdcard/Download/Hf': {
          has_omk_vault: false,
          snapshots: [
            {
              id: '2026-12-10-18-42-11-user_0',
              package: 'app.baly.passenger',
              format: 'neobackup',
              timestamp: '2026-12-10T18:42:11Z',
              label: 'Neo Backup',
              app_label: 'Baly Passenger',
              version_name: '5.14.1',
              version_code: '51401',
              old_uid: 10284,
              compression: 'zstd',
              size_bytes: 54920000,
              split_count: 4,
              parts: ['apk', 'data', 'de'],
              has_apk: true, has_data: true, has_ext: false, has_de: true, has_keystore: false, has_accounts: false, has_ssaid: false
            },
            {
              id: '2026-12-08-09-12-03-user_0',
              package: 'com.termux',
              format: 'neobackup',
              timestamp: '2026-12-08T09:12:03Z',
              label: 'Neo Backup',
              app_label: 'Termux',
              version_name: '0.118.1',
              version_code: '118',
              old_uid: 10291,
              compression: 'zstd',
              size_bytes: 412300900,
              split_count: 1,
              parts: ['apk', 'data', 'ext'],
              has_apk: true, has_data: true, has_ext: true, has_de: false, has_keystore: false, has_accounts: false, has_ssaid: false
            },
            {
              id: '2026-12-05-22-04-55-user_0',
              package: 'org.thoughtcrime.securesms',
              format: 'neobackup',
              timestamp: '2026-12-05T22:04:55Z',
              label: 'Neo Backup',
              app_label: 'Signal',
              version_name: '7.41.2',
              version_code: '74102',
              old_uid: 10248,
              compression: 'zstd',
              size_bytes: 98300112,
              split_count: 2,
              parts: ['apk', 'data'],
              has_apk: true, has_data: true, has_ext: false, has_de: false, has_keystore: false, has_accounts: false, has_ssaid: false
            }
          ]
        }
      },
      fsTree: {
        '/sdcard': ['Download', 'Documents', 'DCIM', 'Pictures', 'Android'],
        '/sdcard/Download': ['VDKeyVault', 'Hf', 'ROMs', 'Modules'],
        '/sdcard/Download/VDKeyVault': [],
        '/sdcard/Download/Hf': [],
        '/sdcard/Download/ROMs': [],
        '/sdcard/Download/Modules': [],
        '/sdcard/Documents': ['Backups'],
        '/storage': ['emulated', 'self'],
        '/storage/emulated': ['0'],
        '/storage/emulated/0': ['Download', 'Documents', 'DCIM']
      },
      jobs: [
        {
          job_id: 'bk_20261212_214000_01',
          type: 'backup',
          state: 'done',
          progress: 100,
          total_items: 2,
          done_items: 2,
          current_item: 'com.bank.alrajhi',
          needs_reboot: false,
          started_at: '2026-12-12T21:40:00Z',
          updated_at: '2026-12-12T21:42:18Z',
          error: '',
          logs: [
            '[21:40:00] Starting backup job bk_20261212_214000_01 -> /sdcard/Download/VDKeyVault',
            '[21:40:02] [1/2] app.baly.passenger: split APKs (4) + data (zstd) + 3 OMK keys + 1 account + SSAID',
            '[21:41:09] [1/2] app.baly.passenger: manifest.json SHA-256 verified',
            '[21:41:11] [2/2] com.bank.alrajhi: split APKs (5) + data (zstd) + 4 OMK keys + SSAID',
            '[21:42:18] [DONE] Backup completed: 2/2 apps succeeded.'
          ]
        }
      ]
    };

    function delay(ms) {
      return new Promise(function (r) { setTimeout(r, ms); });
    }

    function snapshotCountsForRoot(root) {
      var bucket = state.backupsByRoot[root];
      var map = Object.create(null);
      if (!bucket) return map;
      for (var i = 0; i < bucket.snapshots.length; i++) {
        var p = bucket.snapshots[i].package;
        map[p] = (map[p] || 0) + 1;
      }
      return map;
    }

    function detectFormatForRoot(root) {
      var bucket = state.backupsByRoot[root];
      if (!bucket || bucket.snapshots.length === 0) return 'empty';
      var hasV = false;
      var hasN = false;
      for (var i = 0; i < bucket.snapshots.length; i++) {
        if (bucket.snapshots[i].format === 'neobackup') hasN = true;
        else hasV = true;
      }
      if (hasV && hasN) return 'mixed';
      return hasN ? 'neobackup' : 'vdkv';
    }

    function getAppByPkg(pkg) {
      for (var i = 0; i < state.apps.length; i++) {
        if (state.apps[i].package === pkg) return state.apps[i];
      }
      return null;
    }

    function buildOmkStatus() {
      var scoop = [];
      var vecScope = [];
      var viol = [];
      var vecViol = [];
      var orphans = [];
      for (var i = 0; i < state.apps.length; i++) {
        var a = state.apps[i];
        if (a.in_omk) {
          scoop.push(a.package);
          if (PROTECTED_GMS.indexOf(a.package) !== -1) viol.push(a.package);
        }
        if (a.in_vector) {
          vecScope.push(a.package);
          if (PROTECTED_GMS.indexOf(a.package) !== -1) vecViol.push(a.package);
          if (!a.in_omk) orphans.push(a.package);
        }
      }
      return Object.assign({ ok: true }, state.omk, {
        scoop: scoop,
        scoop_count: scoop.length,
        gms_shield_safe: viol.length === 0,
        gms_shield_violations: viol,
        protected_packages: PROTECTED_GMS.slice(),
        vector_scope: vecScope,
        vector_scope_count: vecScope.length,
        orphan_vector_scope: orphans,
        vector_gms_safe: vecViol.length === 0,
        vector_gms_violations: vecViol,
        live_config_sha256: 'demo_seed_sha256_a1b2c3d4e5f6',
        pending_reboot: state.pending_reboot
      });
    }

    function formatJobSummary(j) {
      return {
        ok: true,
        job_id: j.job_id,
        type: j.type,
        state: j.state,
        progress: j.progress,
        total_items: j.total_items,
        done_items: j.done_items,
        current_item: j.current_item,
        needs_reboot: j.needs_reboot,
        started_at: j.started_at,
        updated_at: j.updated_at,
        error: j.error || '',
        log_tail: j.logs.slice(-40).join('\n')
      };
    }

    function simulateAsyncJob(type, items, payload) {
      var id = (type === 'backup' ? 'bk_' : 'rs_') + new Date().toISOString().replace(/[-:TZ.]/g, '').slice(0, 14) + '_' + Math.floor(10 + Math.random() * 89);
      var now = new Date().toISOString();
      var job = {
        job_id: id,
        type: type,
        state: 'running',
        progress: 5,
        total_items: items.length,
        done_items: 0,
        current_item: items[0] ? (items[0].package || items[0]) : '',
        needs_reboot: false,
        started_at: now,
        updated_at: now,
        error: '',
        logs: ['[' + now.slice(11, 19) + '] Launched detached ' + type + ' job ' + id + ' (' + items.length + ' item(s))'],
        _cancelled: false
      };
      state.jobs.unshift(job);

      var idx = 0;
      function step() {
        if (job._cancelled) {
          job.state = 'cancelled';
          job.updated_at = new Date().toISOString();
          job.logs.push('[' + job.updated_at.slice(11, 19) + '] [CANCELLED] Terminated worker process group cleanly.');
          return;
        }
        if (idx >= items.length) {
          job.progress = 100;
          job.state = 'done';
          job.updated_at = new Date().toISOString();
          if (type === 'restore' && (payload.keystore || payload.accounts || payload.ssaid)) {
            job.needs_reboot = true;
            state.pending_reboot = true;
            job.logs.push('[' + job.updated_at.slice(11, 19) + '] [STAGE] Wrote atomic /data/adb/post-fs-data.d/99-vdkv-apply.sh (reboot required).');
          }
          job.logs.push('[' + job.updated_at.slice(11, 19) + '] [DONE] Completed ' + job.done_items + '/' + job.total_items + ' item(s).');
          return;
        }

        var rawItem = items[idx];
        var pkg = typeof rawItem === 'string' ? rawItem : rawItem.package;
        job.current_item = pkg;
        var ts = new Date().toISOString();
        job.updated_at = ts;
        job.logs.push('[' + ts.slice(11, 19) + '] [' + (idx + 1) + '/' + items.length + '] Processing ' + pkg + '...');

        if (type === 'backup') {
          var root = payload.root || state.config.backup_root;
          if (!state.backupsByRoot[root]) {
            state.backupsByRoot[root] = { has_omk_vault: true, snapshots: [] };
          }
          var appObj = getAppByPkg(pkg);
          var snapId = ts.slice(0, 19).replace('T', '_').replace(/:/g, '-') + (payload.label ? '_' + String(payload.label).replace(/[^a-zA-Z0-9_-]/g, '-') : '');
          var parts = [];
          if (payload.apk) parts.push('apk');
          if (payload.data) parts.push('data');
          if (payload.ext) parts.push('ext');
          if (payload.de) parts.push('de');
          if (payload.keystore) parts.push('keystore');
          if (payload.accounts) parts.push('accounts');
          if (payload.ssaid) parts.push('ssaid');

          if (payload.mode === 'overwrite_latest') {
            var existingIdx = state.backupsByRoot[root].snapshots.findIndex(function (s) {
              return s.package === pkg && s.format === 'vdkv';
            });
            if (existingIdx !== -1) {
              state.backupsByRoot[root].snapshots.splice(existingIdx, 1);
            }
          }
          state.backupsByRoot[root].snapshots.unshift({
            id: snapId,
            package: pkg,
            format: 'vdkv',
            timestamp: ts,
            label: payload.label || '',
            app_label: appObj ? appObj.label : pkg,
            version_name: appObj ? appObj.version_name : '1.0',
            version_code: '100',
            old_uid: appObj ? appObj.uid : 10200,
            compression: payload.compression || 'zstd',
            size_bytes: Math.floor(24000000 + Math.random() * 65000000),
            split_count: payload.apk ? 3 : 0,
            parts: parts,
            has_apk: !!payload.apk,
            has_data: !!payload.data,
            has_ext: !!payload.ext,
            has_de: !!payload.de,
            has_keystore: !!payload.keystore,
            has_accounts: !!payload.accounts,
            has_ssaid: !!payload.ssaid
          });
          job.logs.push('[' + ts.slice(11, 19) + '] [OK] ' + pkg + ' -> ' + snapId + ' (' + parts.join(', ') + ')');
        } else {
          job.logs.push('[' + ts.slice(11, 19) + '] [OK] Restored ' + pkg + ' (' + (rawItem.snapshot_id || 'latest') + ')');
        }

        idx += 1;
        job.done_items = idx;
        job.progress = Math.min(95, Math.round((idx / items.length) * 90) + 5);
        setTimeout(step, 950);
      }

      setTimeout(step, 700);
      return { ok: true, job_id: id, type: type, state: 'running' };
    }

    return {
      ping: function () {
        return delay(80).then(function () {
          return { ok: true, mode: 'demo', version: 'v1.0.1', pending_reboot: state.pending_reboot };
        });
      },
      configGet: function () {
        return delay(90).then(function () {
          return Object.assign({ ok: true, config: Object.assign({}, state.config) }, state.config);
        });
      },
      configSet: function (patch) {
        return delay(100).then(function () {
          if (patch.backup_root) state.config.backup_root = patch.backup_root;
          if (patch.compression) state.config.compression = patch.compression;
          if (patch.keep_snapshots) state.config.keep_snapshots = Number(patch.keep_snapshots) || 5;
          if (patch.language) state.config.language = patch.language;
          if (patch.theme) state.config.theme = patch.theme;
          if (patch.add_favorite && state.config.favorites.indexOf(patch.add_favorite) === -1) {
            state.config.favorites.push(patch.add_favorite);
          }
          if (patch.remove_favorite) {
            state.config.favorites = state.config.favorites.filter(function (f) { return f !== patch.remove_favorite; });
          }
          return Object.assign({ ok: true, config: Object.assign({}, state.config) }, state.config);
        });
      },
      listApps: function (filter, root) {
        var activeRoot = root || state.config.backup_root;
        return delay(150).then(function () {
          var counts = snapshotCountsForRoot(activeRoot);
          var list = state.apps.map(function (a) {
            return {
              package: a.package,
              label: a.label,
              uid: a.uid,
              is_system: a.is_system,
              in_omk: a.in_omk,
              in_vector: a.in_vector,
              omk_keys: a.omk_keys,
              hw_keys: a.hw_keys,
              accounts: a.accounts,
              snapshot_count: counts[a.package] || 0,
              readiness: a.readiness,
              protected_gms: PROTECTED_GMS.indexOf(a.package) !== -1
            };
          });
          if (filter === 'user') list = list.filter(function (a) { return !a.is_system; });
          else if (filter === 'system') list = list.filter(function (a) { return a.is_system; });
          else if (filter === 'omk') list = list.filter(function (a) { return a.in_omk; });
          else if (filter === 'backed_up') list = list.filter(function (a) { return a.snapshot_count > 0; });
          return { ok: true, root: activeRoot, total: list.length, apps: list };
        });
      },
      browseDir: function (dirPath) {
        var clean = String(dirPath || state.config.backup_root || '/sdcard').replace(/\/+$/, '') || '/';
        return delay(120).then(function () {
          var parent = clean.lastIndexOf('/') > 0 ? clean.slice(0, clean.lastIndexOf('/')) : '/sdcard';
          var names = state.fsTree[clean] || [];
          var subdirs = names.map(function (name) {
            var full = clean === '/' ? '/' + name : clean + '/' + name;
            return { name: name, path: full, detected_format: detectFormatForRoot(full) };
          });
          var bucket = state.backupsByRoot[clean];
          var fmt = detectFormatForRoot(clean);
          var appsSet = Object.create(null);
          var vCount = 0;
          var nCount = 0;
          if (bucket) {
            bucket.snapshots.forEach(function (s) {
              if (!appsSet[s.package]) {
                appsSet[s.package] = s.format;
                if (s.format === 'neobackup') nCount++;
                else vCount++;
              }
            });
          }
          return {
            ok: true,
            path: clean,
            parent: parent,
            writable: clean.indexOf('/sdcard') === 0 || clean.indexOf('/storage/emulated/0') === 0,
            free_bytes: 148291403776,
            total_bytes: 256000000000,
            detected_format: fmt,
            vdkv_app_count: vCount,
            neobackup_app_count: nCount,
            snapshot_count: bucket ? bucket.snapshots.length : 0,
            is_favorite: state.config.favorites.indexOf(clean) !== -1,
            is_active_root: state.config.backup_root === clean,
            favorites: state.config.favorites.slice(),
            subdirectories: subdirs
          };
        });
      },
      scanBackups: function (root) {
        var target = root || state.config.backup_root;
        return delay(160).then(function () {
          var bucket = state.backupsByRoot[target] || { has_omk_vault: false, snapshots: [] };
          var byPkg = Object.create(null);
          bucket.snapshots.forEach(function (s) {
            if (!byPkg[s.package]) {
              byPkg[s.package] = {
                package: s.package,
                label: s.app_label || s.package,
                formats: [],
                snapshot_count: 0,
                latest_timestamp: s.timestamp,
                snapshots: []
              };
            }
            var g = byPkg[s.package];
            if (g.formats.indexOf(s.format) === -1) g.formats.push(s.format);
            g.snapshots.push(Object.assign({ path: target + '/' + s.package + '/' + s.id }, s));
            g.snapshot_count = g.snapshots.length;
            if (s.timestamp > g.latest_timestamp) g.latest_timestamp = s.timestamp;
          });
          var apps = Object.keys(byPkg).map(function (k) { return byPkg[k]; });
          return {
            ok: true,
            root: target,
            detected_format: detectFormatForRoot(target),
            has_omk_vault: !!bucket.has_omk_vault,
            app_count: apps.length,
            snapshot_count: bucket.snapshots.length,
            apps: apps
          };
        });
      },
      deleteSnapshot: function (root, pkg, snapId) {
        return delay(140).then(function () {
          var bucket = state.backupsByRoot[root];
          if (!bucket) return { ok: false, error: 'root_not_found' };
          var before = bucket.snapshots.length;
          bucket.snapshots = bucket.snapshots.filter(function (s) {
            return !(s.package === pkg && s.id === snapId);
          });
          return { ok: bucket.snapshots.length < before, package: pkg, snapshot_id: snapId };
        });
      },
      verifySnapshot: function (root, pkg, snapId) {
        return delay(220).then(function () {
          var bucket = state.backupsByRoot[root];
          var snap = bucket && bucket.snapshots.find(function (s) { return s.package === pkg && s.id === snapId; });
          if (!snap) return { ok: false, error: 'snapshot_not_found' };
          var filesChecked = (snap.parts ? snap.parts.length : 2) + (snap.split_count || 0);
          var hasKs = Boolean(snap.has_keystore);
          return {
            ok: true,
            valid: true,
            package: pkg,
            snapshot_id: snapId,
            format: snap.format || 'vdkv',
            files_checked: filesChecked,
            failed_files: [],
            keystore_integrity: hasKs ? 'ok' : 'na',
            vault_seed_match: hasKs ? (bucket.has_omk_vault ? 'match' : 'vault_missing') : 'na',
            message_en: 'Verified ' + filesChecked + ' file(s) successfully. Snapshot integrity is intact.',
            message_ar: 'تم التحقق من ' + filesChecked + ' ملف/ملفات بنجاح. سلامة النسخة الاحتياطية مؤكدة.'
          };
        });
      },
      clearAppData: function (pkg) {
        return delay(160).then(function () {
          if (PROTECTED_GMS.indexOf(pkg) !== -1) {
            return { ok: false, blocked: true, error: 'protected_package', package: pkg };
          }
          var app = getAppByPkg(pkg);
          if (!app) return { ok: false, error: 'package_not_installed', package: pkg };
          if (app.is_system) return { ok: false, blocked: true, error: 'system_package_blocked', package: pkg };
          app.hw_keys = 0;
          if (app.in_omk) app.readiness = 'ready';
          return {
            ok: true,
            package: pkg,
            uid: app.uid,
            cleared: true,
            message_en: 'Cleared data for ' + pkg + '. Log in once, then re-inspect.',
            message_ar: 'تم مسح بيانات ' + pkg + '. سجّل الدخول مرة واحدة ثم أعد الفحص.'
          };
        });
      },
      jobStartBackup: function (payload) {
        return delay(90).then(function () {
          var pkgs = Array.isArray(payload.packages) ? payload.packages : [];
          return simulateAsyncJob('backup', pkgs, payload);
        });
      },
      jobStartRestore: function (payload) {
        return delay(90).then(function () {
          var items = Array.isArray(payload.items) ? payload.items : [{ package: payload.package, snapshot_id: payload.snapshot_id }];
          return simulateAsyncJob('restore', items, payload);
        });
      },
      jobStatus: function (jobId) {
        return delay(60).then(function () {
          var j = state.jobs.find(function (x) { return x.job_id === jobId; });
          if (!j) return { ok: false, error: 'job_not_found' };
          return formatJobSummary(j);
        });
      },
      jobList: function () {
        return delay(80).then(function () {
          return { ok: true, jobs: state.jobs.map(formatJobSummary) };
        });
      },
      jobCancel: function (jobId) {
        return delay(70).then(function () {
          var j = state.jobs.find(function (x) { return x.job_id === jobId; });
          if (!j) return { ok: false, error: 'job_not_found' };
          j._cancelled = true;
          j.state = 'cancelled';
          return { ok: true, job_id: jobId, state: 'cancelled' };
        });
      },
      omkStatus: function () {
        return delay(110).then(buildOmkStatus);
      },
      omkAdd: function (pkg, forceUnsafe, withVector) {
        return delay(130).then(function () {
          if (PROTECTED_GMS.indexOf(pkg) !== -1 && !forceUnsafe) {
            return {
              ok: false,
              blocked: true,
              package: pkg,
              error: 'protected_gms_package',
              message_en: 'Blocked: ' + pkg + ' is protected to preserve ROM built-in PIF / TrickyStore.',
              message_ar: 'محظور للحماية: الحزمة ' + pkg + ' محمية للحفاظ على PIF و TrickyStore المدمجين في الروم.'
            };
          }
          var app = getAppByPkg(pkg);
          if (app) {
            app.in_omk = true;
            if (withVector) app.in_vector = true;
            app.readiness = app.hw_keys > 0 ? 'needs_regen' : 'ready';
          }
          return {
            ok: true,
            action: 'add',
            package: pkg,
            vector_synced: Boolean(withVector),
            in_vector_scope: Boolean(app && app.in_vector),
            reloaded: true,
            scoop: buildOmkStatus().scoop
          };
        });
      },
      omkRemove: function (pkg, withVector) {
        return delay(130).then(function () {
          var app = getAppByPkg(pkg);
          if (app) {
            app.in_omk = false;
            if (withVector) app.in_vector = false;
            app.readiness = 'not_in_omk';
          }
          return {
            ok: true,
            action: 'remove',
            package: pkg,
            vector_synced: Boolean(withVector),
            in_vector_scope: Boolean(app && app.in_vector),
            reloaded: true,
            scoop: buildOmkStatus().scoop
          };
        });
      },
      vectorAdd: function (pkg, forceUnsafe) {
        return delay(120).then(function () {
          if (PROTECTED_GMS.indexOf(pkg) !== -1 && !forceUnsafe) {
            return {
              ok: false,
              blocked: true,
              package: pkg,
              error: 'protected_gms_package',
              message_en: 'Blocked: ' + pkg + ' is protected to preserve ROM built-in PIF / TrickyStore.',
              message_ar: 'محظور للحماية: الحزمة ' + pkg + ' محمية للحفاظ على PIF و TrickyStore المدمجين في الروم.'
            };
          }
          var app = getAppByPkg(pkg);
          if (app) app.in_vector = true;
          return {
            ok: true,
            action: 'vector_add',
            package: pkg,
            in_vector_scope: true,
            vector_module_enabled: true,
            vector_scope: buildOmkStatus().vector_scope
          };
        });
      },
      vectorRemove: function (pkg) {
        return delay(120).then(function () {
          var app = getAppByPkg(pkg);
          if (app) app.in_vector = false;
          return {
            ok: true,
            action: 'vector_remove',
            package: pkg,
            in_vector_scope: false,
            vector_scope: buildOmkStatus().vector_scope
          };
        });
      },
      vectorList: function () {
        return delay(90).then(function () {
          var st = buildOmkStatus();
          return {
            ok: true,
            vector_cli_available: st.vector_cli_available,
            vector_module_installed: st.vector_module_installed,
            vector_module_enabled: st.vector_module_enabled,
            count: st.vector_scope.length,
            vector_scope: st.vector_scope,
            orphan_vector_scope: st.orphan_vector_scope,
            vector_gms_safe: st.vector_gms_safe,
            vector_gms_violations: st.vector_gms_violations
          };
        });
      },
      omkReload: function () {
        return delay(100).then(function () {
          return { ok: true, target: 'injector', trigger_file: '/data/adb/omk/restart.injector' };
        });
      },
      omkInspect: function (pkg) {
        return delay(140).then(function () {
          var a = getAppByPkg(pkg);
          var prot = PROTECTED_GMS.indexOf(pkg) !== -1;
          if (!a) {
            return { ok: false, error: 'not_found', package: pkg };
          }
          var hwKeys = [];
          for (var h = 0; h < (a.hw_keys || 0); h++) {
            hwKeys.push({
              id: 9000 + h,
              alias: 'legacy_hw_key_' + (h + 1),
              state: 1,
              is_strongbox: false,
              security_level: 'TEE',
              algorithm_id: 32,
              algorithm: 'AES',
              key_size: 256,
              shadowed_by_omk: false
            });
          }
          var vecRec = false;
          var vecAdvEn = prot
            ? 'Keep Vector (StrongBox Strip) OFF for protected GMS packages.'
            : (a.in_vector
              ? 'Optional: 0 StrongBox/LSKF keys detected. You can turn Vector OFF for pure OMK-only mode.'
              : 'OMK-only mode recommended (0 StrongBox/LSKF keys detected — no Xposed injection needed).');
          var vecAdvAr = prot
            ? 'أبقِ Vector (إزالة StrongBox) مطفأً لحزم GMS المحمية.'
            : (a.in_vector
              ? 'اختياري: لم تُرصد مفاتيح StrongBox أو مقيدة بالقفل. يمكنك إطفاء Vector لتشغيل OMK فقط.'
              : 'وضع OMK فقط كافٍ وموصى به (0 مفاتيح StrongBox — لا حاجة لحقن Xposed).');
          var adviceEn = '';
          var adviceAr = '';
          if (!a.in_omk) {
            adviceEn = prot
              ? 'Protected Google Play / GMS package. Keep out of OhMyKeymint & Vector to preserve ROM built-in PIF / TrickyStore.'
              : 'Not in OhMyKeymint yet. Enable OMK (keep Vector OFF unless StrongBox/LSKF keys appear), then clear app data and log in once.';
            adviceAr = prot
              ? 'حزمة محمية تابعة لخدمات Google Play / GMS. أبقها خارج OhMyKeymint و Vector للحفاظ على PIF و TrickyStore المدمجين في الروم.'
              : 'التطبيق غير مضاف إلى OhMyKeymint بعد. فعّل OMK (وأبقِ Vector مطفأً إلا إذا ظهرت مفاتيح StrongBox)، ثم امسح بيانات التطبيق وسجّل الدخول مرة واحدة.';
          } else if (a.hw_keys > 0) {
            adviceEn = 'App is in OhMyKeymint, but ' + a.hw_keys + ' key(s) still live in Hardware TEE (created before adding to OMK). Clear App Data and re-login once to regenerate portable keys in OMK.';
            adviceAr = 'التطبيق مضاف إلى OhMyKeymint، لكن لا يزال لديه ' + a.hw_keys + ' مفتاح/مفاتيح داخل Hardware TEE. امسح بيانات التطبيق وسجّل الدخول مرة واحدة لإعادة توليد مفاتيح قابلة للنقل داخل OMK.';
          } else {
            adviceEn = 'Ready for Format Data & ROM changes! ' + a.omk_keys + ' portable key(s) in OhMyKeymint, 0 active Hardware TEE keys, 0 super-encrypted keys.';
            adviceAr = 'جاهز تماماً للفرمتة وتغيير الروم! يوجد ' + a.omk_keys + ' مفتاح/مفاتيح قابلة للنقل داخل OhMyKeymint و 0 مفاتيح مرتبطة بالهاردوير.';
          }
          return {
            ok: true,
            package: a.package,
            installed: true,
            uid: a.uid,
            in_omk: a.in_omk,
            in_vector_scope: a.in_vector,
            vector_cli_available: true,
            protected_gms: prot,
            ssaid: a.ssaid,
            omk_key_count: a.omk_keys,
            omk_super_encrypted_count: 0,
            omk_keys: a.omk_key_details,
            hw_key_count: a.hw_keys,
            hw_strongbox_count: 0,
            hw_shadowed_count: 0,
            hw_active_count: a.hw_keys,
            hw_keys: hwKeys,
            vector_recommended: vecRec,
            vector_advice_en: vecAdvEn,
            vector_advice_ar: vecAdvAr,
            account_count: a.accounts,
            account_types: a.accounts > 0 ? [a.package] : [],
            readiness: a.readiness,
            advice_en: adviceEn,
            advice_ar: adviceAr
          };
        });
      },
      vaultBackup: function (root) {
        return delay(260).then(function () {
          var targetRoot = root || state.config.backup_root;
          if (!state.backupsByRoot[targetRoot]) {
            state.backupsByRoot[targetRoot] = { has_omk_vault: true, snapshots: [] };
          } else {
            state.backupsByRoot[targetRoot].has_omk_vault = true;
          }
          return { ok: true, vault_dir: targetRoot + '/_omk_vault', files: ['config.toml', 'injector.toml', 'keybox.xml', 'keymint.dat', 'omk_system_keys.sqlite', 'vector_scope.txt'] };
        });
      },
      vaultRestore: function (root) {
        return delay(280).then(function () {
          state.pending_reboot = true;
          return { ok: true, vault_dir: (root || state.config.backup_root) + '/_omk_vault', needs_reboot: true };
        });
      },
      vaultStatus: function (root) {
        var targetRoot = root || state.config.backup_root;
        var bucket = state.backupsByRoot[targetRoot];
        var hasVault = Boolean(bucket && bucket.has_omk_vault);
        return delay(90).then(function () {
          return {
            ok: true,
            vault_dir: targetRoot + '/_omk_vault',
            exists: hasVault,
            omk_installed: true,
            in_sync: hasVault,
            status: hasVault ? 'synced' : 'missing_vault',
            created_utc: hasVault ? '2026-12-18T17:03:39Z' : '',
            system_key_count: hasVault ? 5 : 0,
            vault_config_sha256: hasVault ? 'demo_seed_sha256_a1b2c3d4e5f6' : '',
            live_config_sha256: 'demo_seed_sha256_a1b2c3d4e5f6',
            has_system_keys: hasVault,
            has_vector_scope: hasVault,
            vector_scope_count: buildOmkStatus().vector_scope.length
          };
        });
      },
      stagingStatus: function () {
        return delay(70).then(function () {
          return {
            ok: true,
            needs_reboot: state.pending_reboot,
            post_fs_script_exists: state.pending_reboot,
            post_fs_script: '/data/adb/post-fs-data.d/99-vdkv-apply.sh',
            staged_keymaster: state.pending_reboot,
            staged_accounts_de: state.pending_reboot,
            staged_ssaid: state.pending_reboot,
            apply_log_tail: ''
          };
        });
      },
      clearStaging: function () {
        return delay(80).then(function () {
          state.pending_reboot = false;
          return { ok: true, cleared: true };
        });
      },
      selfTest: function () {
        return delay(240).then(function () {
          return {
            ok: true,
            passed: true,
            checks: [
              { name: 'arm64 binaries (tar/zstd/gzip/sqlite3/jq/openssl)', ok: true, detail: 'All 8 binaries + 15 libs verified' },
              { name: 'ABX XML converter (abx2xml/xml2abx)', ok: true, detail: 'Static arm64 binaries ready (Android 17 dual-root safe)' },
              { name: 'Active backup folder writable', ok: true, detail: state.config.backup_root + ' (138.1 GB free)' },
              { name: 'OhMyKeymint daemon & injector', ok: true, detail: 'Active + keystore2 injected (0 crashes)' },
              { name: 'EvoX PIF / TrickyStore GMS Shield', ok: true, detail: '0 protected packages in OMK scoop' },
              { name: 'Vector Portable Keystore module', ok: true, detail: 'Enabled (5 scoped apps)' }
            ]
          };
        });
      },
      reboot: function () {
        return delay(120).then(function () {
          state.pending_reboot = false;
          return { ok: true, demo_simulated: true };
        });
      }
    };
  }

  /* ------------------------------------------------------------------------
     Unified Public API (Real KernelSU Bridge OR Preview Mock)
     ------------------------------------------------------------------------ */
  var isDemo = !hasKsuExec();
  var mock = isDemo ? createMockBackend() : null;

  var API = {
    isDemo: isDemo,
    b64EncodeUtf8: b64EncodeUtf8,

    ping: function () {
      if (isDemo) return mock.ping();
      return execCtl('ping', [], { timeoutMs: 6000, coalesceKey: 'ping' });
    },

    configGet: function () {
      if (isDemo) return mock.configGet();
      return execCtl('config-get', [], { timeoutMs: 6000, coalesceKey: 'config-get' });
    },

    configSet: function (patch) {
      if (isDemo) return mock.configSet(patch || {});
      return execCtl('config-set', ['--payload-b64', b64EncodeUtf8(JSON.stringify(patch || {}))], { timeoutMs: 8000 });
    },

    favoritesAdd: function (dirPath) {
      if (isDemo) return mock.configSet({ add_favorite: dirPath });
      return execCtl('favorites-add', [dirPath], { timeoutMs: 8000 });
    },

    favoritesRemove: function (dirPath) {
      if (isDemo) return mock.configSet({ remove_favorite: dirPath });
      return execCtl('favorites-remove', [dirPath], { timeoutMs: 8000 });
    },

    listApps: function (filter, root) {
      if (isDemo) return mock.listApps(filter || 'all', root);
      var args = ['--filter', filter || 'all'];
      if (root) {
        args.push('--root', root);
      }
      return execCtl('list-apps', args, { timeoutMs: 18000, coalesceKey: 'list-apps:' + (filter || 'all') + ':' + (root || '') });
    },

    browseDir: function (dirPath) {
      if (isDemo) return mock.browseDir(dirPath);
      var args = dirPath ? [dirPath] : [];
      return execCtl('browse-dir', args, { timeoutMs: 10000 });
    },

    scanBackups: function (root) {
      if (isDemo) return mock.scanBackups(root);
      var args = root ? [root] : [];
      return execCtl('scan-backups', args, { timeoutMs: 18000, coalesceKey: 'scan-backups:' + (root || '') });
    },

    deleteSnapshot: function (root, pkg, snapId) {
      if (isDemo) return mock.deleteSnapshot(root, pkg, snapId);
      return execCtl('delete-snapshot', [root, pkg, snapId], { timeoutMs: 12000 });
    },

    verifySnapshot: function (root, pkg, snapId) {
      if (isDemo) return mock.verifySnapshot(root, pkg, snapId);
      return execCtl('verify-snapshot', [root, pkg, snapId], { timeoutMs: 25000 });
    },

    clearAppData: function (pkg) {
      if (isDemo) return mock.clearAppData(pkg);
      return execCtl('clear-app-data', [pkg], { timeoutMs: 15000, priority: true });
    },

    jobStartBackup: function (payload) {
      if (isDemo) return mock.jobStartBackup(payload);
      return execCtl('job-start-backup', ['--payload-b64', b64EncodeUtf8(JSON.stringify(payload || {}))], { timeoutMs: 10000, priority: true });
    },

    jobStartRestore: function (payload) {
      if (isDemo) return mock.jobStartRestore(payload);
      return execCtl('job-start-restore', ['--payload-b64', b64EncodeUtf8(JSON.stringify(payload || {}))], { timeoutMs: 10000, priority: true });
    },

    jobStatus: function (jobId) {
      if (isDemo) return mock.jobStatus(jobId);
      return execCtl('job-status', [jobId], { timeoutMs: 6000, coalesceKey: 'job-status:' + jobId });
    },

    jobList: function (limit) {
      if (isDemo) return mock.jobList(limit);
      return execCtl('job-list', [String(limit || 30)], { timeoutMs: 8000, coalesceKey: 'job-list' });
    },

    jobCancel: function (jobId) {
      if (isDemo) return mock.jobCancel(jobId);
      return execCtl('job-cancel', [jobId], { timeoutMs: 6000, priority: true });
    },

    omkStatus: function () {
      if (isDemo) return mock.omkStatus();
      return execCtl('omk-status', [], { timeoutMs: 10000, coalesceKey: 'omk-status' });
    },

    omkAdd: function (pkg, forceUnsafe, withVector) {
      if (isDemo) return mock.omkAdd(pkg, forceUnsafe, withVector);
      var args = [pkg];
      if (forceUnsafe) args.push('--force-unsafe');
      if (withVector) args.push('--with-vector');
      return execCtl('omk-add', args, { timeoutMs: 12000, priority: true });
    },

    omkRemove: function (pkg, withVector) {
      if (isDemo) return mock.omkRemove(pkg, withVector);
      var args = [pkg];
      if (withVector) args.push('--with-vector');
      return execCtl('omk-remove', args, { timeoutMs: 12000, priority: true });
    },

    vectorAdd: function (pkg, forceUnsafe) {
      if (isDemo) return mock.vectorAdd(pkg, forceUnsafe);
      var args = [pkg];
      if (forceUnsafe) args.push('--force-unsafe');
      return execCtl('vector-add', args, { timeoutMs: 12000, priority: true });
    },

    vectorRemove: function (pkg) {
      if (isDemo) return mock.vectorRemove(pkg);
      return execCtl('vector-remove', [pkg], { timeoutMs: 12000, priority: true });
    },

    vectorList: function () {
      if (isDemo) return mock.vectorList();
      return execCtl('vector-list', [], { timeoutMs: 10000, coalesceKey: 'vector-list' });
    },

    omkReload: function (target) {
      if (isDemo) return mock.omkReload(target);
      return execCtl('omk-reload', [target || 'injector'], { timeoutMs: 8000, priority: true });
    },

    omkInspect: function (pkg) {
      if (isDemo) return mock.omkInspect(pkg);
      return execCtl('omk-inspect', [pkg], { timeoutMs: 12000 });
    },

    vaultBackup: function (root) {
      if (isDemo) return mock.vaultBackup(root);
      var args = root ? [root] : [];
      return execCtl('vault-backup', args, { timeoutMs: 25000 });
    },

    vaultRestore: function (root) {
      if (isDemo) return mock.vaultRestore(root);
      var args = root ? [root] : [];
      return execCtl('vault-restore', args, { timeoutMs: 25000 });
    },

    vaultStatus: function (root) {
      if (isDemo) return mock.vaultStatus(root);
      var args = root ? [root] : [];
      return execCtl('vault-status', args, { timeoutMs: 10000, coalesceKey: 'vault-status:' + (root || '') });
    },

    stagingStatus: function () {
      if (isDemo) return mock.stagingStatus();
      return execCtl('staging-status', [], { timeoutMs: 8000, coalesceKey: 'staging-status' });
    },

    clearStaging: function () {
      if (isDemo) return mock.clearStaging();
      return execCtl('clear-staging', [], { timeoutMs: 8000, priority: true });
    },

    selfTest: function () {
      if (isDemo) return mock.selfTest();
      return execCtl('self-test', [], { timeoutMs: 25000 });
    },

    reboot: function () {
      if (isDemo) return mock.reboot();
      return execCtl('reboot', [], { timeoutMs: 6000, priority: true });
    }
  };

  global.VDKV_API = API;
})(window);
