/* ==========================================================================
   VD-KeyVault :: WebUI Application Controller (Zero-Hang, Bilingual RTL/LTR)
   ========================================================================== */
(function (global) {
  'use strict';

  var API = global.VDKV_API;
  var PROTECTED_GMS = ['com.google.android.gms', 'com.google.android.gsf', 'com.android.vending'];

  /* ------------------------------------------------------------------------
     State
     ------------------------------------------------------------------------ */
  var state = {
    lang: 'en',
    langPref: 'auto',
    themePref: 'auto',
    dict: Object.create(null),
    activeTab: 'apps',
    loadedTabs: { apps: false, restore: false, keyvault: false, jobs: false },
    config: {
      backup_root: '/sdcard/Download/VDKeyVault',
      favorites: ['/sdcard/Download/VDKeyVault', '/sdcard/Download/Hf'],
      compression: 'zstd',
      keep_snapshots: 5,
      language: 'auto',
      theme: 'auto'
    },
    pendingReboot: false,
    stagingStatus: null,

    // Tab 1: Apps
    apps: [],
    appsFilter: 'all',
    appsQuery: '',
    selectedPkgs: new Set(),
    renderToken: 0,

    // Tab 2: Restore
    backupsScan: null,
    restoreQuery: '',
    expandedPkgs: new Set(),
    selectedRestorePkgs: new Set(),
    verifyResults: Object.create(null),
    verifyingKeys: new Set(),

    // Tab 3: OMK
    omkStatus: null,
    vaultStatus: null,
    omkScoopQuery: '',
    omkScoopFilter: 'all',
    omkBusyPkgs: new Set(),
    vectorBusyPkgs: new Set(),

    // Tab 4: Jobs
    jobs: [],
    expandedJobLogs: new Set(),
    pollTimerId: null,
    pollingJobIds: new Set(),

    // Modals context
    backupTargetPkgs: [],
    restoreTarget: null,
    restoreBatchItems: null,
    folderPickerContext: 'active', // 'active' | 'settings' | 'backup-modal'
    folderBrowseData: null,
    inspectorPkg: null
  };

  /* ------------------------------------------------------------------------
     Utilities: Safe DOM, Formatting, Debounce, Main-Thread Yield
     ------------------------------------------------------------------------ */
  function $(id) {
    return document.getElementById(id);
  }

  function escapeHtml(str) {
    return String(str == null ? '' : str)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;');
  }

  function yieldToMain() {
    if ('scheduler' in global && global.scheduler && typeof global.scheduler.yield === 'function') {
      return global.scheduler.yield();
    }
    return new Promise(function (resolve) { setTimeout(resolve, 0); });
  }

  function debounce(fn, delayMs) {
    var timer = null;
    return function () {
      var args = arguments;
      var ctx = this;
      if (timer) clearTimeout(timer);
      timer = setTimeout(function () {
        timer = null;
        fn.apply(ctx, args);
      }, delayMs);
    };
  }

  function formatBytes(bytes) {
    var n = Number(bytes);
    if (!Number.isFinite(n) || n <= 0) return '0 B';
    var units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var idx = Math.min(units.length - 1, Math.floor(Math.log(n) / Math.log(1024)));
    var val = n / Math.pow(1024, idx);
    return (val >= 100 || idx === 0 ? val.toFixed(0) : val.toFixed(1)) + ' ' + units[idx];
  }

  function formatDate(iso) {
    if (!iso) return '—';
    var s = String(iso).replace('T', ' ').replace('Z', '');
    return s.length > 16 ? s.slice(0, 16) : s;
  }

  function hashColor(str) {
    var palette = ['#0d9488', '#0284c7', '#4f46e5', '#7c3aed', '#db2777', '#ea580c', '#059669', '#2563eb'];
    var h = 0;
    var s = String(str || 'a');
    for (var i = 0; i < s.length; i++) {
      h = ((h << 5) - h + s.charCodeAt(i)) | 0;
    }
    return palette[Math.abs(h) % palette.length];
  }

  function monogram(name, pkg) {
    var src = String(name || pkg || '?').trim();
    var parts = src.split(/[\s._-]+/).filter(Boolean);
    if (parts.length >= 2) {
      return (parts[0][0] + parts[1][0]).toUpperCase();
    }
    return src.slice(0, 2).toUpperCase();
  }

  function normalizeApp(raw) {
    var pkg = raw.package || raw.pkg || '';
    var label = raw.label || raw.name || raw.app_label || pkg.split('.').pop() || pkg;
    var uid = raw.uid != null ? Number(raw.uid) : 0;
    var isSystem = Boolean(raw.is_system || raw.system);
    var inOmk = Boolean(raw.in_omk || raw.omk);
    var inVec = Boolean(raw.in_vector || raw.in_vector_scope);
    var omkKeys = Number(raw.omk_keys != null ? raw.omk_keys : (raw.omk_key_count || 0));
    var hwKeys = Number(raw.hw_keys != null ? raw.hw_keys : (raw.hw_key_count || 0));
    var accounts = Number(raw.accounts != null ? raw.accounts : (raw.account_count || 0));
    var snaps = Number(raw.snapshot_count != null ? raw.snapshot_count : (raw.snapshots || 0));
    var isProt = Boolean(raw.protected_gms) || PROTECTED_GMS.indexOf(pkg) !== -1;
    var readiness = raw.readiness || (!inOmk ? 'not_in_omk' : (hwKeys > 0 ? 'needs_regen' : 'ready'));
    return {
      package: pkg,
      label: label,
      uid: uid,
      is_system: isSystem,
      in_omk: inOmk,
      in_vector: inVec,
      omk_keys: omkKeys,
      hw_keys: hwKeys,
      accounts: accounts,
      snapshot_count: snaps,
      protected_gms: isProt,
      readiness: readiness
    };
  }

  function showToast(msg, kind) {
    var region = $('toast-region');
    if (!region) return;
    var el = document.createElement('div');
    el.className = 'toast' + (kind === 'error' ? ' is-error' : kind === 'ok' ? ' is-ok' : '');
    el.textContent = msg;
    region.appendChild(el);
    setTimeout(function () {
      if (el.parentNode) el.parentNode.removeChild(el);
    }, 3400);
  }

  /* ------------------------------------------------------------------------
     i18n Engine (English LTR + Arabic RTL)
     ------------------------------------------------------------------------ */
  function t(key, vars) {
    var text = state.dict[key] != null ? state.dict[key] : key;
    if (vars) {
      Object.keys(vars).forEach(function (k) {
        text = text.replace(new RegExp('\\{' + k + '\\}', 'g'), String(vars[k]));
      });
    }
    return text;
  }

  function resolveLang(pref) {
    if (pref === 'ar' || pref === 'en') return pref;
    var nav = (navigator.language || 'en').toLowerCase();
    return nav.indexOf('ar') === 0 ? 'ar' : 'en';
  }

  function loadTranslations(lang) {
    return fetch('./i18n/' + lang + '.json')
      .then(function (r) {
        if (!r.ok) throw new Error('HTTP ' + r.status);
        return r.json();
      })
      .catch(function () {
        return {};
      });
  }

  function applyStaticI18n() {
    document.documentElement.lang = state.lang;
    document.documentElement.dir = state.lang === 'ar' ? 'rtl' : 'ltr';
    var chip = $('lang-chip-label');
    if (chip) chip.textContent = state.lang === 'ar' ? 'EN' : 'AR';

    var nodes = document.querySelectorAll('[data-i18n]');
    for (var i = 0; i < nodes.length; i++) {
      var k = nodes[i].getAttribute('data-i18n');
      if (state.dict[k] != null) nodes[i].textContent = state.dict[k];
    }
    var phs = document.querySelectorAll('[data-i18n-placeholder]');
    for (var j = 0; j < phs.length; j++) {
      var pk = phs[j].getAttribute('data-i18n-placeholder');
      if (state.dict[pk] != null) phs[j].setAttribute('placeholder', state.dict[pk]);
    }
    var arias = document.querySelectorAll('[data-i18n-aria]');
    for (var m = 0; m < arias.length; m++) {
      var ak = arias[m].getAttribute('data-i18n-aria');
      if (state.dict[ak] != null) arias[m].setAttribute('aria-label', state.dict[ak]);
    }
    updateEnvPill();
  }

  function setLanguage(pref, persistRemote) {
    state.langPref = pref || 'auto';
    var resolved = resolveLang(state.langPref);
    state.lang = resolved;
    try {
      if (state.langPref === 'auto') localStorage.removeItem('vdkv_lang');
      else localStorage.setItem('vdkv_lang', resolved);
    } catch (_) {}

    return loadTranslations(resolved).then(function (dict) {
      state.dict = dict;
      applyStaticI18n();
      rerenderActiveViews();
      if (persistRemote) {
        API.configSet({ language: state.langPref }).catch(function () {});
      }
    });
  }

  /* ------------------------------------------------------------------------
     Adaptive Theme Engine (Modern Web Guidance: color-scheme + meta)
     ------------------------------------------------------------------------ */
  function getEffectiveTheme() {
    if (state.themePref === 'dark' || state.themePref === 'light') return state.themePref;
    return global.matchMedia && global.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
  }

  function applyTheme(pref, persistRemote) {
    state.themePref = (pref === 'dark' || pref === 'light') ? pref : 'auto';
    var meta = document.querySelector('meta[name="color-scheme"]');
    if (state.themePref === 'auto') {
      if (meta) meta.content = 'light dark';
      delete document.documentElement.dataset.theme;
      try { localStorage.removeItem('vdkv_theme'); } catch (_) {}
    } else {
      if (meta) meta.content = state.themePref;
      document.documentElement.dataset.theme = state.themePref;
      try { localStorage.setItem('vdkv_theme', state.themePref); } catch (_) {}
    }
    var sel = $('set-theme');
    if (sel) sel.value = state.themePref;
    if (persistRemote) {
      API.configSet({ theme: state.themePref }).catch(function () {});
    }
  }

  function toggleThemeQuick() {
    var rendered = getEffectiveTheme();
    var target = rendered === 'dark' ? 'light' : 'dark';
    var sysDark = global.matchMedia && global.matchMedia('(prefers-color-scheme: dark)').matches;
    var sysScheme = sysDark ? 'dark' : 'light';
    // Per Modern Web Guidance dark-mode-toggle: revert to system if target matches OS
    var nextPref = target === sysScheme ? 'auto' : target;
    applyTheme(nextPref, true);
  }

  /* ------------------------------------------------------------------------
     Dialog Helpers & Light-Dismiss Fallback (Modern Web Guidance)
     ------------------------------------------------------------------------ */
  function initDialogSupport() {
    // Progressive fallback for browsers lacking <dialog closedby="any">
    if (!('closedBy' in HTMLDialogElement.prototype)) {
      var isOutside = function (e, dialog) {
        var r = dialog.getBoundingClientRect();
        return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
      };
      var dialogs = document.querySelectorAll('dialog[closedby="any"]');
      for (var i = 0; i < dialogs.length; i++) {
        (function (dlg) {
          var pressedOut = false;
          dlg.addEventListener('pointerdown', function (e) { pressedOut = isOutside(e, dlg); });
          dlg.addEventListener('pointerup', function (e) { if (pressedOut && isOutside(e, dlg)) dlg.close(); });
        })(dialogs[i]);
      }
    }

    document.addEventListener('click', function (e) {
      var btn = e.target && e.target.closest ? e.target.closest('[data-close-dialog]') : null;
      if (!btn) return;
      var id = btn.getAttribute('data-close-dialog');
      var dlg = $(id);
      if (dlg && dlg.open) dlg.close();
    });
  }

  function openConfirm(title, body, okLabel, isDanger) {
    return new Promise(function (resolve) {
      var dlg = $('confirm-dialog');
      $('confirm-dialog-title').textContent = title;
      $('confirm-dialog-body').textContent = body;
      var okBtn = $('confirm-dialog-ok');
      okBtn.textContent = okLabel || t('app.confirm');
      okBtn.className = 'btn ' + (isDanger === false ? 'btn-primary' : 'btn-danger');

      function onClose() {
        dlg.removeEventListener('close', onClose);
        var val = dlg.returnValue;
        dlg.returnValue = '';
        resolve(val === 'confirm');
      }
      dlg.addEventListener('close', onClose);
      dlg.showModal();
    });
  }

  /* ------------------------------------------------------------------------
     Global UI Sync (Reboot Banner, Active Folder, Env Pill)
     ------------------------------------------------------------------------ */
  function updateEnvPill() {
    var pill = $('env-pill');
    if (!pill) return;
    pill.hidden = false;
    if (API.isDemo) {
      pill.textContent = t('app.demoBadge');
      pill.title = t('app.demoHint');
      pill.classList.remove('is-online');
    } else {
      pill.textContent = t('app.onlineBadge');
      pill.title = '';
      pill.classList.add('is-online');
    }
  }

  function renderStagingBadges() {
    var box = $('reboot-staged-badges');
    if (!box) return;
    var st = state.stagingStatus;
    if (!st || !state.pendingReboot) {
      box.innerHTML = '';
      return;
    }
    var pills = [];
    if (st.staged_keymaster) pills.push('<span class="badge badge-danger">' + escapeHtml(t('banner.stagedKeystore')) + '</span>');
    if (st.staged_accounts_de) pills.push('<span class="badge badge-danger">' + escapeHtml(t('banner.stagedAccountsDe')) + '</span>');
    if (st.staged_ssaid) pills.push('<span class="badge badge-danger">' + escapeHtml(t('banner.stagedSsaid')) + '</span>');
    box.innerHTML = pills.join('');
  }

  function refreshStagingStatus() {
    return API.stagingStatus().then(function (st) {
      if (st && st.ok) {
        state.stagingStatus = st;
        if (typeof st.needs_reboot === 'boolean') {
          state.pendingReboot = st.needs_reboot;
          var banner = $('reboot-banner');
          if (banner) banner.hidden = !state.pendingReboot;
        }
        renderStagingBadges();
      }
    }).catch(function () {});
  }

  function updateRebootBanner(needed) {
    if (typeof needed === 'boolean') {
      state.pendingReboot = needed;
    }
    var banner = $('reboot-banner');
    if (banner) banner.hidden = !state.pendingReboot;
    if (state.pendingReboot) {
      refreshStagingStatus();
    } else {
      state.stagingStatus = null;
      renderStagingBadges();
    }
  }

  function syncActiveFolderUI() {
    var root = state.config.backup_root || '/sdcard/Download/VDKeyVault';
    var a = $('apps-active-folder');
    if (a) a.textContent = root;
    var r = $('restore-active-folder');
    if (r) r.textContent = root;
    var s = $('set-backup-dir');
    if (s) s.value = root;
  }

  function syncSettingsForm() {
    syncActiveFolderUI();
    var c = $('set-compression');
    if (c) c.value = state.config.compression || 'zstd';
    var k = $('set-keep-snapshots');
    if (k) k.value = String(state.config.keep_snapshots != null ? state.config.keep_snapshots : 5);
    var l = $('set-language');
    if (l) l.value = state.langPref || state.config.language || 'auto';
    var th = $('set-theme');
    if (th) th.value = state.themePref || state.config.theme || 'auto';
  }

  /* ------------------------------------------------------------------------
     Navigation (Lazy Tab Loading — eliminates VD-Backup boot call storm)
     ------------------------------------------------------------------------ */
  function switchTab(tabName) {
    if (!tabName) return;
    state.activeTab = tabName;

    var sections = document.querySelectorAll('.view-section');
    for (var i = 0; i < sections.length; i++) {
      sections[i].hidden = sections[i].getAttribute('data-view') !== tabName;
    }

    var navItems = document.querySelectorAll('.nav-item');
    for (var j = 0; j < navItems.length; j++) {
      var active = navItems[j].getAttribute('data-nav') === tabName;
      if (active) navItems[j].setAttribute('aria-current', 'page');
      else navItems[j].removeAttribute('aria-current');
    }

    var fabWrap = $('apps-fab-wrap');
    if (fabWrap) fabWrap.hidden = tabName !== 'apps' || state.selectedPkgs.size === 0;
    var rFabWrap = $('restore-fab-wrap');
    if (rFabWrap) rFabWrap.hidden = tabName !== 'restore' || state.selectedRestorePkgs.size === 0;

    if (tabName === 'apps' && !state.loadedTabs.apps) {
      loadApps(false);
    } else if (tabName === 'restore' && !state.loadedTabs.restore) {
      loadBackups();
    } else if (tabName === 'keyvault' && !state.loadedTabs.keyvault) {
      loadKeyvault();
    } else if (tabName === 'jobs') {
      loadJobs();
      syncSettingsForm();
    }
  }

  function rerenderActiveViews() {
    renderStagingBadges();
    if (state.loadedTabs.apps) renderAppsList();
    if (state.loadedTabs.restore) renderBackupsList();
    if (state.loadedTabs.keyvault) {
      renderOmkHealth();
      renderOmkScoopList();
    }
    renderJobsList();
    syncSettingsForm();
  }

  /* ------------------------------------------------------------------------
     TAB 1: APPS & BACKUP (Chunked Incremental Rendering for 300+ Apps)
     ------------------------------------------------------------------------ */
  function renderSkeletons(container, count) {
    var frag = document.createDocumentFragment();
    for (var i = 0; i < count; i++) {
      var div = document.createElement('div');
      div.className = 'skeleton-card';
      frag.appendChild(div);
    }
    container.replaceChildren(frag);
  }

  function loadApps(forceRefresh) {
    var listEl = $('apps-list');
    if (!state.loadedTabs.apps || forceRefresh) {
      renderSkeletons(listEl, 5);
    }
    return API.listApps('all', state.config.backup_root).then(function (res) {
      if (!res || !res.ok) {
        throw new Error((res && (res.message || res.error)) || t('apps.loadError'));
      }
      state.apps = (res.apps || []).map(normalizeApp);
      state.loadedTabs.apps = true;
      renderAppsList();
      if (state.loadedTabs.keyvault) {
        renderOmkScoopList();
      }
    }).catch(function (err) {
      listEl.innerHTML =
        '<div class="empty-state"><h3>' + escapeHtml(t('apps.loadError')) + '</h3>' +
        '<p>' + escapeHtml(err.message || '') + '</p>' +
        '<button type="button" class="btn btn-tonal btn-sm" id="btn-retry-apps">' + escapeHtml(t('app.retry')) + '</button></div>';
      var retry = $('btn-retry-apps');
      if (retry) retry.addEventListener('click', function () { loadApps(true); });
    });
  }

  function getFilteredApps() {
    var q = state.appsQuery.trim().toLowerCase();
    var f = state.appsFilter;
    return state.apps.filter(function (a) {
      if (f === 'user' && a.is_system) return false;
      if (f === 'system' && !a.is_system) return false;
      if (f === 'omk' && !a.in_omk) return false;
      if (f === 'needs_regen' && a.readiness !== 'needs_regen') return false;
      if (f === 'backedup' && a.snapshot_count <= 0) return false;
      if (q) {
        if (a.label.toLowerCase().indexOf(q) === -1 && a.package.toLowerCase().indexOf(q) === -1) {
          return false;
        }
      }
      return true;
    });
  }

  function buildAppCardElement(app, idx) {
    var card = document.createElement('article');
    card.className = 'app-card' + (state.selectedPkgs.has(app.package) ? ' is-selected' : '') + (idx >= 8 ? ' deferred-card' : '');
    card.setAttribute('role', 'listitem');
    card.dataset.pkg = app.package;

    var badges = [];
    if (app.in_omk) {
      badges.push('<span class="badge badge-ok">&#10003; ' + escapeHtml(t('apps.badgeOmk')) + '</span>');
    }
    if (app.in_vector) {
      badges.push('<span class="badge badge-info">&#9889; ' + escapeHtml(t('apps.badgeVector')) + '</span>');
    }
    if (app.protected_gms) {
      badges.push('<span class="badge badge-danger">&#128737; ' + escapeHtml(t('apps.badgeGmsProtected')) + '</span>');
    }
    if (app.hw_keys > 0) {
      badges.push('<span class="badge badge-warn">&#9888; ' + escapeHtml(t('apps.badgeHwKeys', { count: app.hw_keys })) + '</span>');
    } else if (app.in_omk && app.readiness === 'needs_regen') {
      badges.push('<span class="badge badge-warn">&#9888; ' + escapeHtml(t('apps.badgeNeedsAction')) + '</span>');
    }
    if (app.accounts > 0) {
      badges.push('<span class="badge badge-info">&#10003; ' + escapeHtml(t('apps.badgeAccounts', { count: app.accounts })) + '</span>');
    }
    if (app.snapshot_count > 0) {
      badges.push('<span class="badge badge-accent">' + escapeHtml(t('apps.badgeSnapshots', { count: app.snapshot_count })) + '</span>');
    }
    if (app.is_system) {
      badges.push('<span class="badge badge-muted">' + escapeHtml(t('apps.badgeSystem')) + '</span>');
    }

    card.innerHTML =
      '<label class="app-check-wrap">' +
        '<input type="checkbox" class="app-checkbox" data-action="select-app" data-pkg="' + escapeHtml(app.package) + '"' + (state.selectedPkgs.has(app.package) ? ' checked' : '') + ' aria-label="' + escapeHtml(app.label) + '">' +
      '</label>' +
      '<div class="app-avatar" style="background:' + hashColor(app.package) + '" aria-hidden="true">' + escapeHtml(monogram(app.label, app.package)) + '</div>' +
      '<div class="app-body">' +
        '<div class="app-head">' +
          '<div class="app-title-group">' +
            '<div class="app-name">' + escapeHtml(app.label) + '</div>' +
            '<span class="app-pkg" dir="ltr">' + escapeHtml(app.package) + ' &middot; ' + escapeHtml(t('apps.uid', { uid: app.uid })) + '</span>' +
          '</div>' +
          '<div class="app-card-actions">' +
            '<button type="button" class="btn btn-ghost btn-xs" data-action="inspect-app" data-pkg="' + escapeHtml(app.package) + '">' + escapeHtml(t('apps.inspectBtn')) + '</button>' +
            '<button type="button" class="btn btn-tonal btn-xs" data-action="quick-backup" data-pkg="' + escapeHtml(app.package) + '">' + escapeHtml(t('apps.quickBackup')) + '</button>' +
          '</div>' +
        '</div>' +
        '<div class="badges-row">' + badges.join('') + '</div>' +
      '</div>';

    return card;
  }

  function updateSelectionUI() {
    var count = state.selectedPkgs.size;
    var fabWrap = $('apps-fab-wrap');
    var fabLbl = $('btn-backup-selected-label');
    if (fabWrap) fabWrap.hidden = state.activeTab !== 'apps' || count === 0;
    if (fabLbl) fabLbl.textContent = t('apps.backupFab', { count: count });

    var cntLbl = $('apps-count-label');
    if (cntLbl) {
      var shown = getFilteredApps().length;
      var base = t('apps.totalCount', { shown: shown, total: state.apps.length });
      cntLbl.textContent = count > 0 ? base + ' · ' + t('apps.selectedCount', { count: count }) : base;
    }
  }

  async function renderAppsList() {
    var listEl = $('apps-list');
    var token = ++state.renderToken;
    var filtered = getFilteredApps();
    updateSelectionUI();

    if (filtered.length === 0) {
      listEl.innerHTML =
        '<div class="empty-state"><h3>' + escapeHtml(t('apps.emptyTitle')) + '</h3>' +
        '<p>' + escapeHtml(t('apps.emptyBody')) + '</p></div>';
      return;
    }

    listEl.replaceChildren();
    var CHUNK = 35;
    var deadline = performance.now() + 45;
    var frag = document.createDocumentFragment();

    for (var i = 0; i < filtered.length; i++) {
      if (token !== state.renderToken) return;
      frag.appendChild(buildAppCardElement(filtered[i], i));
      if ((i + 1) % CHUNK === 0 || performance.now() >= deadline) {
        listEl.appendChild(frag);
        frag = document.createDocumentFragment();
        await yieldToMain();
        deadline = performance.now() + 45;
      }
    }
    if (token === state.renderToken && frag.childNodes.length > 0) {
      listEl.appendChild(frag);
    }
  }

  function openBackupModal(pkgs) {
    if (!pkgs || pkgs.length === 0) return;
    state.backupTargetPkgs = pkgs.slice();
    $('backup-dialog-subtitle').textContent = t('backupModal.subtitle', { count: pkgs.length });
    $('backup-modal-folder').textContent = state.config.backup_root || '/sdcard/Download/VDKeyVault';
    $('backup-label-input').value = '';

    var compRadios = document.querySelectorAll('input[name="backup-compression"]');
    var defComp = state.config.compression || 'zstd';
    for (var i = 0; i < compRadios.length; i++) {
      compRadios[i].checked = compRadios[i].value === defComp;
    }
    $('backup-dialog').showModal();
  }

  function submitBackupJob() {
    var apk = $('opt-bk-apk').checked ? 1 : 0;
    var data = $('opt-bk-data').checked ? 1 : 0;
    var ext = $('opt-bk-ext').checked ? 1 : 0;
    var de = $('opt-bk-de').checked ? 1 : 0;
    var keystore = $('opt-bk-keystore').checked ? 1 : 0;
    var accounts = $('opt-bk-accounts').checked ? 1 : 0;
    var ssaid = $('opt-bk-ssaid').checked ? 1 : 0;

    if (!apk && !data && !ext && !de && !keystore && !accounts && !ssaid) {
      showToast(t('backupModal.noPartsError'), 'error');
      return;
    }

    var modeEl = document.querySelector('input[name="backup-mode"]:checked');
    var compEl = document.querySelector('input[name="backup-compression"]:checked');
    var payload = {
      root: state.config.backup_root,
      backup_root: state.config.backup_root,
      mode: modeEl ? modeEl.value : 'new_snapshot',
      label: ($('backup-label-input').value || '').trim(),
      compression: compEl ? compEl.value : (state.config.compression || 'zstd'),
      keep_snapshots: Number(state.config.keep_snapshots) || 5,
      apk: apk,
      data: data,
      ext: ext,
      de: de,
      keystore: keystore,
      accounts: accounts,
      ssaid: ssaid,
      packages: state.backupTargetPkgs.slice()
    };

    var btn = $('btn-confirm-backup');
    btn.disabled = true;
    API.jobStartBackup(payload).then(function (res) {
      btn.disabled = false;
      if (!res || !res.ok || !res.job_id) {
        showToast((res && (res.message || res.error)) || 'Backup start failed', 'error');
        return;
      }
      $('backup-dialog').close();
      state.selectedPkgs.clear();
      updateSelectionUI();
      showToast(t('jobs.startedToast', { id: res.job_id }), 'ok');
      state.expandedJobLogs.add(res.job_id);
      trackJob(res.job_id);
      switchTab('jobs');
    }).catch(function (err) {
      btn.disabled = false;
      showToast(err.message || 'Backup start failed', 'error');
    });
  }

  /* ------------------------------------------------------------------------
     TAB 2: RESTORE & FOLDERS (Snapshot History + Neo Backup Detection)
     ------------------------------------------------------------------------ */
  function formatLabelForType(fmt) {
    if (fmt === 'neobackup') return t('restore.formatNeo');
    if (fmt === 'mixed') return t('restore.formatMixed');
    if (fmt === 'vdkv') return t('restore.formatVdkv');
    return t('restore.formatEmpty');
  }

  function formatBadgeClass(fmt) {
    if (fmt === 'neobackup') return 'badge-info';
    if (fmt === 'mixed') return 'badge-warn';
    if (fmt === 'vdkv') return 'badge-accent';
    return 'badge-muted';
  }

  function renderBackupsHeader() {
    var scan = state.backupsScan;
    var fmt = (scan && scan.detected_format) || 'empty';
    var badge = $('restore-folder-badge');
    if (badge) {
      badge.textContent = formatLabelForType(fmt);
      badge.className = 'badge ' + formatBadgeClass(fmt);
    }
    var stats = $('restore-folder-stats');
    if (stats) {
      stats.textContent =
        t('folderPicker.appsDetected', { count: (scan && scan.app_count) || 0 }) +
        ' · ' + t('restore.snapshotsCount', { count: (scan && scan.snapshot_count) || 0 });
    }
  }

  function loadBackups() {
    var listEl = $('restore-list');
    renderSkeletons(listEl, 4);
    syncActiveFolderUI();

    return API.scanBackups(state.config.backup_root).then(function (res) {
      state.backupsScan = res && res.ok ? res : { ok: true, root: state.config.backup_root, detected_format: 'empty', app_count: 0, snapshot_count: 0, apps: [] };
      state.loadedTabs.restore = true;
      state.selectedRestorePkgs.clear();
      state.expandedPkgs.clear();
      if (Array.isArray(state.backupsScan.apps) && state.backupsScan.apps.length <= 2) {
        for (var i = 0; i < state.backupsScan.apps.length; i++) {
          state.expandedPkgs.add(state.backupsScan.apps[i].package);
        }
      }
      state.verifyResults = Object.create(null);

      renderBackupsHeader();
      renderBackupsList();
    }).catch(function (err) {
      state.backupsScan = null;
      state.selectedRestorePkgs.clear();
      renderBackupsHeader();
      updateRestoreSelectionUI();
      listEl.innerHTML =
        '<div class="empty-state"><h3>' + escapeHtml(t('restore.emptyTitle')) + '</h3>' +
        '<p>' + escapeHtml(err.message || '') + '</p></div>';
    });
  }

  function getFilteredBackupGroups() {
    var scan = state.backupsScan;
    if (!scan || !Array.isArray(scan.apps)) return [];
    var q = state.restoreQuery.trim().toLowerCase();
    return scan.apps.filter(function (g) {
      if (!q) return true;
      return (g.label || '').toLowerCase().indexOf(q) !== -1 || (g.package || '').toLowerCase().indexOf(q) !== -1;
    });
  }

  function updateRestoreSelectionUI() {
    var count = state.selectedRestorePkgs.size;
    var rFabWrap = $('restore-fab-wrap');
    var rFabLbl = $('btn-restore-selected-label');
    if (rFabWrap) rFabWrap.hidden = state.activeTab !== 'restore' || count === 0;
    if (rFabLbl) rFabLbl.textContent = t('restore.restoreSelectedFab', { count: count });

    var cntLbl = $('restore-count-label');
    if (cntLbl) {
      var total = (state.backupsScan && Array.isArray(state.backupsScan.apps)) ? state.backupsScan.apps.length : 0;
      var shown = getFilteredBackupGroups().length;
      var base = t('apps.totalCount', { shown: shown, total: total });
      cntLbl.textContent = count > 0 ? base + ' · ' + t('apps.selectedCount', { count: count }) : base;
    }
  }

  function renderVerifyBadgeHtml(vr) {
    if (!vr) return '';
    var ok = Boolean(vr.valid);
    var seedPill = '';
    if (vr.vault_seed_match === 'match') {
      seedPill = ' <span class="badge badge-ok">' + escapeHtml(t('restore.vaultSeedMatch')) + '</span>';
    } else if (vr.vault_seed_match === 'mismatch') {
      seedPill = ' <span class="badge badge-danger">' + escapeHtml(t('restore.vaultSeedMismatch')) + '</span>';
    } else if (vr.vault_seed_match === 'vault_missing') {
      seedPill = ' <span class="badge badge-warn">' + escapeHtml(t('restore.vaultSeedMissing')) + '</span>';
    }
    var msg = state.lang === 'ar' ? (vr.message_ar || vr.message_en) : (vr.message_en || vr.message_ar);
    var title = ok
      ? '&#9989; ' + escapeHtml(t('restore.verifyOk', { count: vr.files_checked || 0 }))
      : '&#9888;&#65039; ' + escapeHtml(t('restore.verifyFail'));
    return (
      '<div class="verify-result ' + (ok ? 'is-ok' : 'is-fail') + '">' +
        '<div><strong>' + title + '</strong>' + seedPill + '</div>' +
        (msg ? '<div>' + escapeHtml(msg) + '</div>' : '') +
      '</div>'
    );
  }

  function renderBackupsList() {
    var listEl = $('restore-list');
    var scan = state.backupsScan;
    var scanRoot = (scan && scan.root) || state.config.backup_root;
    renderBackupsHeader();
    updateRestoreSelectionUI();
    if (!scan || !Array.isArray(scan.apps) || scan.apps.length === 0) {
      listEl.innerHTML =
        '<div class="empty-state"><h3>' + escapeHtml(t('restore.emptyTitle')) + '</h3>' +
        '<p>' + escapeHtml(t('restore.emptyBody')) + '</p></div>';
      return;
    }

    var apps = getFilteredBackupGroups();

    if (apps.length === 0) {
      listEl.innerHTML =
        '<div class="empty-state"><h3>' + escapeHtml(t('apps.emptyTitle')) + '</h3>' +
        '<p>' + escapeHtml(t('apps.emptyBody')) + '</p></div>';
      return;
    }

    var frag = document.createDocumentFragment();
    for (var i = 0; i < apps.length; i++) {
      var group = apps[i];
      var expanded = state.expandedPkgs.has(group.package);
      var selected = state.selectedRestorePkgs.has(group.package);
      var card = document.createElement('article');
      card.className = 'backup-group-card' + (expanded ? ' is-expanded' : '') + (selected ? ' is-selected' : '');
      card.setAttribute('role', 'listitem');

      var fmtBadges = (group.formats || []).map(function (f) {
        return '<span class="badge ' + formatBadgeClass(f) + '">' + escapeHtml(formatLabelForType(f)) + '</span>';
      }).join('');

      var snapsHtml = '';
      if (expanded) {
        var tiles = (group.snapshots || []).map(function (snap) {
          var vKey = scanRoot + '::' + group.package + '::' + snap.id;
          var verifying = state.verifyingKeys.has(vKey);
          var vr = state.verifyResults[vKey] || null;
          var partPills = (snap.parts || []).map(function (p) {
            return '<span class="badge badge-muted">' + escapeHtml(p.toUpperCase()) + '</span>';
          }).join('');
          var metaBits = [];
          if (snap.version_name) metaBits.push(t('restore.version') + ' ' + snap.version_name);
          if (snap.size_bytes) metaBits.push(formatBytes(snap.size_bytes));
          if (snap.split_count > 1) metaBits.push(t('restore.splits', { count: snap.split_count }));
          return (
            '<div class="snapshot-tile">' +
              '<div class="snapshot-tile-head">' +
                '<div>' +
                  '<div class="snapshot-id" dir="ltr">' + escapeHtml(snap.id) + '</div>' +
                  '<div class="meta-text">' + escapeHtml(formatDate(snap.timestamp)) + (snap.label ? ' · ' + escapeHtml(snap.label) : '') + '</div>' +
                '</div>' +
                '<span class="badge ' + formatBadgeClass(snap.format) + '">' + escapeHtml(formatLabelForType(snap.format)) + '</span>' +
              '</div>' +
              '<div class="meta-text">' + escapeHtml(metaBits.join(' · ')) + '</div>' +
              '<div class="badges-row">' + partPills + '</div>' +
              renderVerifyBadgeHtml(vr) +
              '<div class="snapshot-actions">' +
                '<button type="button" class="btn btn-primary btn-sm" data-action="open-restore" data-pkg="' + escapeHtml(group.package) + '" data-snap="' + escapeHtml(snap.id) + '">' + escapeHtml(t('restore.restoreBtn')) + '</button>' +
                '<button type="button" class="btn btn-tonal btn-sm" data-action="verify-snap" data-pkg="' + escapeHtml(group.package) + '" data-snap="' + escapeHtml(snap.id) + '"' + (verifying ? ' disabled' : '') + '>' + escapeHtml(verifying ? t('restore.verifying') : t('restore.verifyBtn')) + '</button>' +
                '<button type="button" class="btn btn-danger-ghost btn-sm" data-action="delete-snap" data-pkg="' + escapeHtml(group.package) + '" data-snap="' + escapeHtml(snap.id) + '">' + escapeHtml(t('restore.deleteSnapBtn')) + '</button>' +
              '</div>' +
            '</div>'
          );
        }).join('');
        snapsHtml = '<div class="snapshot-history">' + tiles + '</div>';
      }

      card.innerHTML =
        '<div class="backup-group-head">' +
          '<label class="app-check-wrap">' +
            '<input type="checkbox" class="app-checkbox" data-action="select-restore-app" data-pkg="' + escapeHtml(group.package) + '"' + (selected ? ' checked' : '') + ' aria-label="' + escapeHtml(group.label || group.package) + '">' +
          '</label>' +
          '<button type="button" class="backup-group-trigger" data-action="toggle-group" data-pkg="' + escapeHtml(group.package) + '" aria-expanded="' + (expanded ? 'true' : 'false') + '">' +
            '<div class="app-avatar" style="background:' + hashColor(group.package) + '" aria-hidden="true">' + escapeHtml(monogram(group.label, group.package)) + '</div>' +
            '<div class="backup-group-info">' +
              '<div class="app-name">' + escapeHtml(group.label || group.package) + '</div>' +
              '<span class="app-pkg" dir="ltr">' + escapeHtml(group.package) + '</span>' +
              '<div class="badges-row" style="margin-block-start:5px">' +
                fmtBadges +
                '<span class="badge badge-muted">' + escapeHtml(t('restore.snapshotsCount', { count: group.snapshot_count })) + '</span>' +
                '<span class="badge badge-muted">' + escapeHtml(t('restore.latestAt', { date: formatDate(group.latest_timestamp) })) + '</span>' +
              '</div>' +
            '</div>' +
            '<svg class="icon chevron" viewBox="0 0 24 24" aria-hidden="true"><path d="m6 9 6 6 6-6" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>' +
          '</button>' +
        '</div>' +
        snapsHtml;

      frag.appendChild(card);
    }
    listEl.replaceChildren(frag);
  }

  function handleVerifySnapshot(pkg, snapId) {
    var root = (state.backupsScan && state.backupsScan.root) || state.config.backup_root;
    var key = root + '::' + pkg + '::' + snapId;
    if (state.verifyingKeys.has(key)) return;
    state.verifyingKeys.add(key);
    renderBackupsList();

    API.verifySnapshot(root, pkg, snapId).then(function (res) {
      state.verifyingKeys.delete(key);
      var curRoot = (state.backupsScan && state.backupsScan.root) || state.config.backup_root;
      if (curRoot !== root) return;
      if (!res || !res.ok) {
        showToast((res && (res.message || res.error)) || t('restore.verifyFail'), 'error');
        renderBackupsList();
        return;
      }
      state.verifyResults[key] = res;
      var msg = state.lang === 'ar' ? (res.message_ar || res.message_en) : (res.message_en || res.message_ar);
      showToast(msg || (res.valid ? t('restore.verifyOk', { count: res.files_checked || 0 }) : t('restore.verifyFail')), res.valid ? 'ok' : 'error');
      renderBackupsList();
    }).catch(function (err) {
      state.verifyingKeys.delete(key);
      var curRoot = (state.backupsScan && state.backupsScan.root) || state.config.backup_root;
      if (curRoot !== root) return;
      showToast(err.message || t('restore.verifyFail'), 'error');
      renderBackupsList();
    });
  }

  function findSnapshot(pkg, snapId) {
    if (!state.backupsScan || !state.backupsScan.apps) return null;
    for (var i = 0; i < state.backupsScan.apps.length; i++) {
      if (state.backupsScan.apps[i].package === pkg) {
        var snaps = state.backupsScan.apps[i].snapshots || [];
        for (var j = 0; j < snaps.length; j++) {
          if (snaps[j].id === snapId) return snaps[j];
        }
      }
    }
    return null;
  }

  function openRestoreModal(pkg, snapId) {
    var snap = findSnapshot(pkg, snapId);
    if (!snap) return;
    state.restoreBatchItems = null;
    state.restoreTarget = { root: state.backupsScan.root || state.config.backup_root, package: pkg, snapshot: snap };

    $('restore-dialog-subtitle').textContent = t('restoreModal.subtitle', { pkg: pkg, snap: snapId });
    $('restore-neo-notice').hidden = snap.format !== 'neobackup';

    var defs = [
      { key: 'apk', avail: Boolean(snap.has_apk), title: t('backupModal.partApk'), desc: t('backupModal.partApkDesc') },
      { key: 'data', avail: Boolean(snap.has_data), title: t('backupModal.partData'), desc: t('backupModal.partDataDesc') },
      { key: 'ext', avail: Boolean(snap.has_ext), title: t('backupModal.partExt'), desc: t('backupModal.partExtDesc') },
      { key: 'de', avail: Boolean(snap.has_de), title: t('backupModal.partDe'), desc: t('backupModal.partDeDesc') },
      { key: 'keystore', avail: Boolean(snap.has_keystore), title: t('backupModal.partKeystore'), desc: t('backupModal.partKeystoreDesc') },
      { key: 'accounts', avail: Boolean(snap.has_accounts), title: t('backupModal.partAccounts'), desc: t('backupModal.partAccountsDesc') },
      { key: 'ssaid', avail: Boolean(snap.has_ssaid), title: t('backupModal.partSsaid'), desc: t('backupModal.partSsaidDesc') }
    ];

    var list = $('restore-parts-list');
    list.innerHTML = defs.map(function (d) {
      return (
        '<label class="toggle-row' + (d.avail ? '' : ' is-disabled') + '">' +
          '<span class="toggle-copy"><strong>' + escapeHtml(d.title) + '</strong><small>' + escapeHtml(d.desc) + '</small></span>' +
          '<input type="checkbox" class="switch" role="switch" data-restore-part="' + d.key + '"' + (d.avail ? ' checked' : ' disabled') + '>' +
        '</label>'
      );
    }).join('');

    var needsHint = Boolean(snap.has_keystore || snap.has_accounts || snap.has_ssaid);
    $('restore-reboot-hint').hidden = !needsHint;
    $('restore-dialog').showModal();
  }

  function openBatchRestoreModal(pkgs) {
    if (!pkgs || pkgs.length === 0 || !state.backupsScan || !Array.isArray(state.backupsScan.apps)) return;
    var root = state.backupsScan.root || state.config.backup_root;
    var items = [];
    var avail = { apk: false, data: false, ext: false, de: false, keystore: false, accounts: false, ssaid: false };
    var hasNeo = false;

    for (var i = 0; i < state.backupsScan.apps.length; i++) {
      var g = state.backupsScan.apps[i];
      if (pkgs.indexOf(g.package) === -1) continue;
      var latest = Array.isArray(g.snapshots) && g.snapshots.length > 0 ? g.snapshots[0] : null;
      if (!latest) continue;
      items.push({ package: g.package, snapshot_id: latest.id, root: root });
      if (latest.format === 'neobackup') hasNeo = true;
      if (latest.has_apk) avail.apk = true;
      if (latest.has_data) avail.data = true;
      if (latest.has_ext) avail.ext = true;
      if (latest.has_de) avail.de = true;
      if (latest.has_keystore) avail.keystore = true;
      if (latest.has_accounts) avail.accounts = true;
      if (latest.has_ssaid) avail.ssaid = true;
    }
    if (items.length === 0) return;

    state.restoreTarget = null;
    state.restoreBatchItems = { root: root, items: items };

    $('restore-dialog-subtitle').textContent = t('restoreModal.batchSubtitle', { count: items.length });
    $('restore-neo-notice').hidden = !hasNeo;

    var defs = [
      { key: 'apk', avail: avail.apk, title: t('backupModal.partApk'), desc: t('backupModal.partApkDesc') },
      { key: 'data', avail: avail.data, title: t('backupModal.partData'), desc: t('backupModal.partDataDesc') },
      { key: 'ext', avail: avail.ext, title: t('backupModal.partExt'), desc: t('backupModal.partExtDesc') },
      { key: 'de', avail: avail.de, title: t('backupModal.partDe'), desc: t('backupModal.partDeDesc') },
      { key: 'keystore', avail: avail.keystore, title: t('backupModal.partKeystore'), desc: t('backupModal.partKeystoreDesc') },
      { key: 'accounts', avail: avail.accounts, title: t('backupModal.partAccounts'), desc: t('backupModal.partAccountsDesc') },
      { key: 'ssaid', avail: avail.ssaid, title: t('backupModal.partSsaid'), desc: t('backupModal.partSsaidDesc') }
    ];

    var list = $('restore-parts-list');
    list.innerHTML = defs.map(function (d) {
      return (
        '<label class="toggle-row' + (d.avail ? '' : ' is-disabled') + '">' +
          '<span class="toggle-copy"><strong>' + escapeHtml(d.title) + '</strong><small>' + escapeHtml(d.desc) + '</small></span>' +
          '<input type="checkbox" class="switch" role="switch" data-restore-part="' + d.key + '"' + (d.avail ? ' checked' : ' disabled') + '>' +
        '</label>'
      );
    }).join('');

    $('restore-reboot-hint').hidden = !(avail.keystore || avail.accounts || avail.ssaid);
    $('restore-dialog').showModal();
  }

  function submitRestoreJob() {
    if (!state.restoreTarget && !state.restoreBatchItems) return;
    var checks = document.querySelectorAll('#restore-parts-list input[data-restore-part]');
    var flags = { apk: 0, data: 0, ext: 0, de: 0, keystore: 0, accounts: 0, ssaid: 0 };
    var any = false;
    for (var i = 0; i < checks.length; i++) {
      var k = checks[i].getAttribute('data-restore-part');
      if (checks[i].checked && !checks[i].disabled) {
        flags[k] = 1;
        any = true;
      }
    }
    if (!any) {
      showToast(t('restoreModal.noPartsError'), 'error');
      return;
    }

    var payload;
    if (state.restoreBatchItems) {
      payload = Object.assign({
        root: state.restoreBatchItems.root,
        items: state.restoreBatchItems.items.slice()
      }, flags);
    } else {
      payload = Object.assign({
        root: state.restoreTarget.root,
        package: state.restoreTarget.package,
        snapshot_id: state.restoreTarget.snapshot.id,
        items: [{
          package: state.restoreTarget.package,
          snapshot_id: state.restoreTarget.snapshot.id,
          root: state.restoreTarget.root
        }]
      }, flags);
    }

    var btn = $('btn-confirm-restore');
    btn.disabled = true;
    API.jobStartRestore(payload).then(function (res) {
      btn.disabled = false;
      if (!res || !res.ok || !res.job_id) {
        showToast((res && (res.message || res.error)) || 'Restore start failed', 'error');
        return;
      }
      $('restore-dialog').close();
      state.selectedRestorePkgs.clear();
      updateRestoreSelectionUI();
      showToast(t('jobs.startedToast', { id: res.job_id }), 'ok');
      state.expandedJobLogs.add(res.job_id);
      trackJob(res.job_id);
      switchTab('jobs');
    }).catch(function (err) {
      btn.disabled = false;
      showToast(err.message || 'Restore start failed', 'error');
    });
  }

  function handleDeleteSnapshot(pkg, snapId) {
    var root = (state.backupsScan && state.backupsScan.root) || state.config.backup_root;
    openConfirm(
      t('restore.deleteConfirmTitle'),
      t('restore.deleteConfirmBody', { pkg: pkg, snap: snapId }),
      t('app.delete'),
      true
    ).then(function (confirmed) {
      if (!confirmed) return;
      API.deleteSnapshot(root, pkg, snapId).then(function (res) {
        if (!res || !res.ok) {
          showToast((res && (res.message || res.error)) || 'Delete failed', 'error');
          return;
        }
        showToast(t('restore.deleteDone'), 'ok');
        loadBackups();
        if (state.loadedTabs.apps) loadApps(false);
      }).catch(function (err) {
        showToast(err.message || 'Delete failed', 'error');
      });
    });
  }

  /* ------------------------------------------------------------------------
     INTERACTIVE FOLDER PICKER MODAL
     ------------------------------------------------------------------------ */
  function openFolderPicker(context) {
    state.folderPickerContext = context || 'active';
    var startPath = state.config.backup_root || '/sdcard/Download';
    $('folder-dialog').showModal();
    browseFolderTo(startPath);
  }

  function browseFolderTo(dirPath) {
    var list = $('folder-subdirs-list');
    list.innerHTML = '<div class="skeleton-card" style="block-size:48px"></div><div class="skeleton-card" style="block-size:48px"></div>';

    API.browseDir(dirPath).then(function (res) {
      if (!res || !res.ok) {
        // Fallback safely to /sdcard if requested dir does not exist yet
        if (dirPath !== '/sdcard' && dirPath !== '/sdcard/Download') {
          browseFolderTo('/sdcard/Download');
          return;
        }
        list.innerHTML = '<p class="meta-text">' + escapeHtml((res && res.message) || 'Cannot browse directory') + '</p>';
        return;
      }
      state.folderBrowseData = res;
      if (Array.isArray(res.favorites)) {
        state.config.favorites = res.favorites;
      }
      renderFolderPicker(res);
    }).catch(function (err) {
      list.innerHTML = '<p class="meta-text">' + escapeHtml(err.message || 'Browse failed') + '</p>';
    });
  }

  function renderFolderPicker(data) {
    $('folder-path-input').value = data.path;

    // Bookmarks chips
    var bmWrap = $('folder-bookmarks-list');
    var favs = state.config.favorites || [];
    bmWrap.innerHTML = favs.map(function (fp) {
      var active = fp === data.path;
      return '<button type="button" class="filter-chip" dir="ltr" data-action="folder-go" data-path="' + escapeHtml(fp) + '" aria-pressed="' + (active ? 'true' : 'false') + '">' + escapeHtml(fp) + '</button>';
    }).join('');

    // Current dir metadata
    var totalApps = Number(data.vdkv_app_count || 0) + Number(data.neobackup_app_count || 0);
    var meta = $('folder-current-meta');
    meta.innerHTML =
      '<div class="badges-row">' +
        '<span class="badge ' + (data.writable ? 'badge-ok' : 'badge-danger') + '">' + escapeHtml(data.writable ? t('folderPicker.writable') : t('folderPicker.readOnly')) + '</span>' +
        '<span class="badge ' + formatBadgeClass(data.detected_format) + '">' + escapeHtml(formatLabelForType(data.detected_format)) + '</span>' +
        (totalApps > 0 ? '<span class="badge badge-muted">' + escapeHtml(t('folderPicker.appsDetected', { count: totalApps })) + '</span>' : '') +
      '</div>' +
      '<span class="meta-text">' + escapeHtml(t('app.freeSpace')) + ': ' + escapeHtml(formatBytes(data.free_bytes)) + '</span>';

    var bmBtn = $('btn-folder-bookmark-toggle');
    bmBtn.textContent = data.is_favorite ? t('folderPicker.removeBookmark') : t('folderPicker.saveBookmark');

    // Subdirectories
    var rows = [];
    if (data.parent && data.parent !== data.path) {
      rows.push(
        '<button type="button" class="folder-item" data-action="folder-go" data-path="' + escapeHtml(data.parent) + '">' +
          '<span class="folder-item-left"><span aria-hidden="true">&#8593;</span><span class="folder-item-name">.. (' + escapeHtml(t('folderPicker.upDir')) + ')</span></span>' +
        '</button>'
      );
    }

    var subdirs = data.subdirectories || [];
    for (var i = 0; i < subdirs.length; i++) {
      var sd = subdirs[i];
      var badge = sd.detected_format && sd.detected_format !== 'empty'
        ? '<span class="badge ' + formatBadgeClass(sd.detected_format) + '">' + escapeHtml(formatLabelForType(sd.detected_format)) + '</span>'
        : '';
      rows.push(
        '<button type="button" class="folder-item" data-action="folder-go" data-path="' + escapeHtml(sd.path) + '">' +
          '<span class="folder-item-left"><span aria-hidden="true">&#128193;</span><span class="folder-item-name" dir="ltr">' + escapeHtml(sd.name) + '</span></span>' +
          badge +
        '</button>'
      );
    }

    if (rows.length === 0) {
      rows.push('<p class="meta-text" style="padding:12px;text-align:center">' + escapeHtml(t('folderPicker.emptyDir')) + '</p>');
    }
    $('folder-subdirs-list').innerHTML = rows.join('');
  }

  function applySelectedFolder() {
    if (!state.folderBrowseData || !state.folderBrowseData.path) return;
    var chosen = state.folderBrowseData.path;
    state.config.backup_root = chosen;
    syncActiveFolderUI();
    $('folder-dialog').close();

    if (state.folderPickerContext === 'backup-modal') {
      var bf = $('backup-modal-folder');
      if (bf) bf.textContent = chosen;
    }

    API.configSet({ backup_root: chosen }).then(function () {
      showToast(t('settings.savedToast'), 'ok');
      state.loadedTabs.restore = false;
      state.loadedTabs.keyvault = false;
      state.vaultStatus = null;
      if (state.activeTab === 'restore') loadBackups();
      else if (state.activeTab === 'keyvault') loadKeyvault();
      if (state.loadedTabs.apps) loadApps(false);
    }).catch(function (err) {
      showToast(err.message || 'Failed to save folder', 'error');
    });
  }

  function toggleCurrentFolderBookmark() {
    if (!state.folderBrowseData || !state.folderBrowseData.path) return;
    var p = state.folderBrowseData.path;
    var op = state.folderBrowseData.is_favorite ? API.favoritesRemove(p) : API.favoritesAdd(p);
    op.then(function (res) {
      if (res && res.ok && Array.isArray(res.favorites)) {
        state.config.favorites = res.favorites;
      }
      browseFolderTo(p);
    }).catch(function (err) {
      showToast(err.message || 'Bookmark update failed', 'error');
    });
  }

  /* ------------------------------------------------------------------------
     TAB 3: KEYVAULT / OHMYKEYMINT DASHBOARD, SCOOP MANAGER & INSPECTOR
     ------------------------------------------------------------------------ */
  function loadKeyvault() {
    var grid = $('omk-health-grid');
    grid.innerHTML = '<div class="skeleton-card"></div><div class="skeleton-card"></div><div class="skeleton-card"></div><div class="skeleton-card"></div>';

    var tasks = [
      API.omkStatus(),
      API.vaultStatus(state.config.backup_root).catch(function () { return null; })
    ];
    if (!state.loadedTabs.apps) {
      tasks.push(API.listApps('all', state.config.backup_root));
    }

    Promise.all(tasks).then(function (results) {
      var status = results[0];
      var vStatus = results[1];
      state.omkStatus = status && status.ok ? status : null;
      state.vaultStatus = vStatus && vStatus.ok ? vStatus : null;
      if (results[2] && results[2].ok) {
        state.apps = (results[2].apps || []).map(normalizeApp);
        state.loadedTabs.apps = true;
      }
      state.loadedTabs.keyvault = true;
      if (state.omkStatus && typeof state.omkStatus.pending_reboot === 'boolean') {
        updateRebootBanner(state.omkStatus.pending_reboot);
      }
      renderOmkHealth();
      renderOmkScoopList();
    }).catch(function (err) {
      grid.innerHTML = '<div class="callout callout-danger">' + escapeHtml(err.message || 'OMK status failed') + '</div>';
    });
  }

  function renderVaultSyncStatus() {
    var badge = $('omk-vault-sync-badge');
    var detail = $('omk-vault-sync-detail');
    if (!badge || !detail) return;
    var vs = state.vaultStatus;
    if (!vs) {
      badge.hidden = true;
      detail.hidden = true;
      return;
    }
    badge.hidden = false;
    detail.hidden = false;
    if (vs.status === 'synced') {
      badge.className = 'badge badge-ok';
      badge.textContent = t('omk.vaultSynced');
      detail.textContent = t('omk.vaultMeta', { keys: vs.system_key_count || 0, date: formatDate(vs.created_utc) });
      detail.style.color = '';
    } else if (vs.status === 'out_of_sync') {
      badge.className = 'badge badge-danger';
      badge.textContent = t('omk.vaultOutOfSync');
      detail.textContent = t('omk.vaultOutOfSyncHint');
      detail.style.color = 'var(--danger)';
    } else {
      badge.className = 'badge badge-warn';
      badge.textContent = t('omk.vaultMissing');
      detail.textContent = t('omk.vaultMissingHint');
      detail.style.color = 'var(--warn)';
    }
  }

  function recomputeOmkOrphans() {
    if (!state.omkStatus) return;
    var scoopSet = new Set(state.omkStatus.scoop || []);
    var vecArr = state.omkStatus.vector_scope || [];
    state.omkStatus.orphan_vector_scope = vecArr.filter(function (p) { return !scoopSet.has(p); });
    state.omkStatus.vector_scope_count = vecArr.length;
  }

  function renderOmkHealth() {
    var grid = $('omk-health-grid');
    var s = state.omkStatus;
    if (!s) return;

    var kmOk = Boolean(s.keymint_daemon_running);
    var injOk = Boolean(s.injector_daemon_running || s.keystore2_injected);
    var vecOk = Boolean(s.vector_module_installed && s.vector_module_enabled);
    var orphans = Array.isArray(s.orphan_vector_scope) ? s.orphan_vector_scope : [];
    var shieldOk = s.gms_shield_safe !== false && s.vector_gms_safe !== false;
    var allViol = [].concat(s.gms_shield_violations || [], s.vector_gms_violations || []);

    var vecDetail = t('omk.vectorScopeCount', { count: (s.vector_scope && s.vector_scope.length) || 0 });
    if (orphans.length > 0) {
      vecDetail += ' · ' + t('omk.orphanVectorDetail', { count: orphans.length });
    }

    var cards = [
      {
        tone: !s.omk_installed ? 'is-danger' : (kmOk ? 'is-ok' : 'is-warn'),
        title: t('omk.daemonKeymint'),
        badgeCls: !s.omk_installed ? 'badge-danger' : (kmOk ? 'badge-ok' : 'badge-warn'),
        badgeTxt: !s.omk_installed ? t('omk.statusMissing') : (kmOk ? t('omk.statusRunning') : t('omk.statusStopped')),
        detail: (s.omk_version || 'OhMyKeymint') + ' · ' + t('omk.crashCount', { count: s.crash_count || 0 })
      },
      {
        tone: injOk ? 'is-ok' : 'is-warn',
        title: t('omk.daemonInjector'),
        badgeCls: injOk ? 'badge-ok' : 'badge-warn',
        badgeTxt: s.keystore2_injected ? t('omk.statusInjected') : (s.injector_daemon_running ? t('omk.statusRunning') : t('omk.statusStopped')),
        detail: 'injector.toml: ' + (s.injector_exists ? t('app.yes') : t('app.no'))
      },
      {
        tone: (!vecOk || orphans.length > 0) ? 'is-warn' : 'is-ok',
        title: t('omk.vectorModule'),
        badgeCls: vecOk ? 'badge-ok' : 'badge-warn',
        badgeTxt: vecOk ? t('omk.statusEnabled') : (s.vector_module_installed ? t('omk.statusDisabled') : t('omk.statusMissing')),
        detail: vecDetail
      },
      {
        tone: shieldOk ? 'is-ok' : 'is-danger',
        title: t('omk.gmsShield'),
        badgeCls: shieldOk ? 'badge-ok' : 'badge-danger',
        badgeTxt: shieldOk ? t('omk.statusSafe') : t('omk.statusWarning'),
        detail: shieldOk ? t('omk.gmsIsolatedDetail') : allViol.join(', ')
      }
    ];

    grid.innerHTML = cards.map(function (c) {
      return (
        '<div class="health-card ' + c.tone + '">' +
          '<div class="health-card-top">' +
            '<span class="health-card-title">' + escapeHtml(c.title) + '</span>' +
            '<span class="badge ' + c.badgeCls + '">' + escapeHtml(c.badgeTxt) + '</span>' +
          '</div>' +
          '<div class="health-card-detail">' + escapeHtml(c.detail) + '</div>' +
        '</div>'
      );
    }).join('');

    var summary = $('omk-scoop-summary');
    if (summary) {
      summary.textContent = t('omk.vectorScopeSummary', {
        omk: s.scoop_count || 0,
        vec: (s.vector_scope && s.vector_scope.length) || 0
      });
    }
    renderVaultSyncStatus();
  }

  function renderOmkScoopList() {
    var listEl = $('omk-scoop-list');
    var q = state.omkScoopQuery.trim().toLowerCase();
    var f = state.omkScoopFilter || 'all';
    var scoopSet = new Set((state.omkStatus && state.omkStatus.scoop) || []);
    var vecSet = new Set((state.omkStatus && state.omkStatus.vector_scope) || []);
    var vecAvail = !state.omkStatus || state.omkStatus.vector_cli_available !== false;

    // Show apps in OMK/Vector first, then user apps, then protected GMS (clearly locked)
    var sorted = state.apps.slice().sort(function (a, b) {
      var aIn = (scoopSet.has(a.package) || a.in_omk ? 2 : 0) + (vecSet.has(a.package) || a.in_vector ? 1 : 0);
      var bIn = (scoopSet.has(b.package) || b.in_omk ? 2 : 0) + (vecSet.has(b.package) || b.in_vector ? 1 : 0);
      if (aIn !== bIn) return bIn - aIn;
      if (a.protected_gms !== b.protected_gms) return a.protected_gms ? 1 : -1;
      if (a.is_system !== b.is_system) return a.is_system ? 1 : -1;
      return a.label.localeCompare(b.label);
    });

    var filtered = sorted.filter(function (a) {
      var inOmk = scoopSet.has(a.package) || a.in_omk;
      var inVec = vecSet.has(a.package) || a.in_vector;
      if (f === 'omk' && !inOmk) return false;
      if (f === 'vector' && !inVec) return false;
      if (f === 'needs_regen' && a.readiness !== 'needs_regen') return false;
      if (!q) return !a.is_system || inOmk || inVec || a.protected_gms;
      return a.label.toLowerCase().indexOf(q) !== -1 || a.package.toLowerCase().indexOf(q) !== -1;
    }).slice(0, 100);

    if (filtered.length === 0) {
      listEl.innerHTML = '<p class="meta-text" style="padding:14px;text-align:center">' + escapeHtml(t('apps.emptyTitle')) + '</p>';
      return;
    }

    var frag = document.createDocumentFragment();
    for (var i = 0; i < filtered.length; i++) {
      var app = filtered[i];
      var inOmk = scoopSet.has(app.package) || app.in_omk;
      var inVec = vecSet.has(app.package) || app.in_vector;
      var omkLocked = app.protected_gms && !inOmk;
      var vecLocked = (!vecAvail) || (app.protected_gms && !inVec);
      var omkBusy = state.omkBusyPkgs.has(app.package);
      var vecBusy = state.vectorBusyPkgs.has(app.package);
      var isOrphanVec = inVec && !inOmk;

      var row = document.createElement('div');
      row.className = 'scoop-row' + (app.protected_gms ? ' is-protected' : '');
      row.setAttribute('role', 'listitem');

      var statusPills = '';
      if (app.protected_gms) {
        statusPills += ' <span class="badge badge-danger">&#128274; ' + escapeHtml(t('apps.badgeGmsProtected')) + '</span>';
      }
      if (isOrphanVec) {
        statusPills += ' <span class="badge badge-warn">' + escapeHtml(t('omk.badgeOrphanVector')) + '</span>';
      } else if (inOmk && app.readiness === 'needs_regen') {
        statusPills += app.hw_keys > 0
          ? ' <span class="badge badge-warn">&#9888; ' + escapeHtml(t('apps.badgeHwKeys', { count: app.hw_keys })) + '</span>'
          : ' <span class="badge badge-warn">&#9888; ' + escapeHtml(t('apps.badgeNeedsAction')) + '</span>';
      }

      row.innerHTML =
        '<div class="scoop-row-info">' +
          '<div class="app-name">' + escapeHtml(app.label) + statusPills + '</div>' +
          '<span class="app-pkg" dir="ltr">' + escapeHtml(app.package) + '</span>' +
          (app.protected_gms ? '<div class="meta-text" style="color:var(--danger);margin-block-start:2px">' + escapeHtml(t('omk.gmsLockedNote')) + '</div>' : '') +
        '</div>' +
        '<div class="scoop-row-actions">' +
          '<button type="button" class="btn btn-ghost btn-xs" data-action="inspect-app" data-pkg="' + escapeHtml(app.package) + '">' + escapeHtml(t('apps.inspectBtn')) + '</button>' +
          '<label class="switch-chip' + (omkLocked || omkBusy ? ' is-disabled' : '') + '">' +
            '<span class="switch-chip-lbl">' + escapeHtml(t('omk.labelOmk')) + '</span>' +
            '<input type="checkbox" class="switch switch-sm" role="switch" data-action="toggle-omk" data-pkg="' + escapeHtml(app.package) + '"' +
              (inOmk ? ' checked' : '') + (omkLocked || omkBusy ? ' disabled' : '') +
              ' aria-label="' + escapeHtml(t('omk.labelOmk') + ': ' + app.label) + '">' +
          '</label>' +
          '<label class="switch-chip is-vector' + (vecLocked || vecBusy ? ' is-disabled' : '') + '">' +
            '<span class="switch-chip-lbl">' + escapeHtml(t('omk.labelVector')) + '</span>' +
            '<input type="checkbox" class="switch switch-sm switch-vector" role="switch" data-action="toggle-vector" data-pkg="' + escapeHtml(app.package) + '"' +
              (inVec ? ' checked' : '') + (vecLocked || vecBusy ? ' disabled' : '') +
              ' aria-label="' + escapeHtml(t('omk.labelVector') + ': ' + app.label) + '">' +
          '</label>' +
        '</div>';

      frag.appendChild(row);
    }
    listEl.replaceChildren(frag);
  }

  function handleOmkToggle(pkg, enable) {
    if (enable && PROTECTED_GMS.indexOf(pkg) !== -1) {
      showToast(t('omk.gmsBlockedToast', { pkg: pkg }), 'error');
      renderOmkScoopList();
      return;
    }

    state.omkBusyPkgs.add(pkg);
    renderOmkScoopList();

    var call = enable ? API.omkAdd(pkg) : API.omkRemove(pkg);
    call.then(function (res) {
      state.omkBusyPkgs.delete(pkg);
      if (!res || !res.ok) {
        var msg = (res && (state.lang === 'ar' ? res.message_ar : res.message_en)) || (res && res.error) || 'OMK update failed';
        showToast(msg, 'error');
        renderOmkScoopList();
        return;
      }
      if (state.omkStatus && Array.isArray(res.scoop)) {
        state.omkStatus.scoop = res.scoop;
        state.omkStatus.scoop_count = res.scoop.length;
        recomputeOmkOrphans();
      }
      for (var i = 0; i < state.apps.length; i++) {
        if (state.apps[i].package === pkg) {
          state.apps[i].in_omk = enable;
          if (typeof res.in_vector_scope === 'boolean') state.apps[i].in_vector = res.in_vector_scope;
          state.apps[i].readiness = !enable ? 'not_in_omk' : (state.apps[i].hw_keys > 0 ? 'needs_regen' : 'ready');
        }
      }
      showToast(enable ? t('omk.addedToast', { pkg: pkg }) : t('omk.removedToast', { pkg: pkg }), 'ok');
      renderOmkHealth();
      renderOmkScoopList();
      if (state.loadedTabs.apps) renderAppsList();
    }).catch(function (err) {
      state.omkBusyPkgs.delete(pkg);
      showToast(err.message || 'OMK update failed', 'error');
      renderOmkScoopList();
    });
  }

  function handleVectorToggle(pkg, enable) {
    if (enable && PROTECTED_GMS.indexOf(pkg) !== -1) {
      showToast(t('omk.vectorGmsBlockedToast', { pkg: pkg }), 'error');
      renderOmkScoopList();
      return;
    }

    state.vectorBusyPkgs.add(pkg);
    renderOmkScoopList();

    var call = enable ? API.vectorAdd(pkg) : API.vectorRemove(pkg);
    call.then(function (res) {
      state.vectorBusyPkgs.delete(pkg);
      if (!res || !res.ok) {
        var msg = (res && (state.lang === 'ar' ? res.message_ar : res.message_en)) || (res && res.error) || 'Vector update failed';
        showToast(msg, 'error');
        renderOmkScoopList();
        return;
      }
      if (state.omkStatus && Array.isArray(res.vector_scope)) {
        state.omkStatus.vector_scope = res.vector_scope;
        if (typeof res.vector_module_enabled === 'boolean') {
          state.omkStatus.vector_module_enabled = res.vector_module_enabled;
        }
        recomputeOmkOrphans();
      }
      for (var i = 0; i < state.apps.length; i++) {
        if (state.apps[i].package === pkg) {
          state.apps[i].in_vector = Boolean(res.in_vector_scope);
        }
      }
      showToast(enable ? t('omk.vectorAddedToast', { pkg: pkg }) : t('omk.vectorRemovedToast', { pkg: pkg }), 'ok');
      renderOmkHealth();
      renderOmkScoopList();
      if (state.loadedTabs.apps) renderAppsList();
    }).catch(function (err) {
      state.vectorBusyPkgs.delete(pkg);
      showToast(err.message || 'Vector update failed', 'error');
      renderOmkScoopList();
    });
  }

  /* ------------------------------------------------------------------------
     APP KEYSTORE INSPECTOR MODAL
     ------------------------------------------------------------------------ */
  function openInspectorModal(pkg) {
    state.inspectorPkg = pkg;
    $('inspector-pkg-label').textContent = pkg;
    $('inspector-body').innerHTML = '<div class="skeleton-card"></div><div class="skeleton-card"></div>';
    $('inspector-footer').innerHTML = '<button type="button" class="btn btn-ghost" data-close-dialog="inspector-dialog">' + escapeHtml(t('app.close')) + '</button>';
    var dlg = $('inspector-dialog');
    if (dlg && !dlg.open) dlg.showModal();

    API.omkInspect(pkg).then(function (res) {
      if (state.inspectorPkg !== pkg) return;
      if (!res || !res.ok) {
        var msg = (res && (state.lang === 'ar' ? (res.message_ar || res.message_en) : (res.message_en || res.message_ar))) || (res && res.error) || 'Inspection failed';
        $('inspector-body').innerHTML = '<div class="callout callout-danger">' + escapeHtml(msg) + '</div>';
        return;
      }
      renderInspectorModal(res);
    }).catch(function (err) {
      if (state.inspectorPkg !== pkg) return;
      $('inspector-body').innerHTML = '<div class="callout callout-danger">' + escapeHtml(err.message || 'Inspection failed') + '</div>';
    });
  }

  function renderInspectorModal(data) {
    var tone = data.readiness === 'ready' ? 'callout-ok' : (data.readiness === 'needs_regen' ? 'callout-warn' : 'callout-info');
    var readyTitle = data.readiness === 'ready'
      ? '&#9989; ' + t('inspector.readinessReady')
      : (data.readiness === 'needs_regen'
        ? '&#9888;&#65039; ' + t('inspector.readinessNeedsRegen')
        : t('inspector.readinessNotInOmk'));
    var advice = state.lang === 'ar' ? (data.advice_ar || data.advice_en) : (data.advice_en || data.advice_ar);
    var vecAdvice = state.lang === 'ar' ? (data.vector_advice_ar || data.vector_advice_en) : (data.vector_advice_en || data.vector_advice_ar);

    var hwActive = data.hw_active_count != null ? Number(data.hw_active_count) : Number(data.hw_key_count || 0);
    var vecRecBadge = data.vector_recommended
      ? '<span class="badge badge-warn">' + escapeHtml(t('inspector.vecRecNeeded')) + '</span>'
      : '<span class="badge badge-ok">' + escapeHtml(t('inspector.vecRecOptional')) + '</span>';

    var omkDisabled = Boolean(data.protected_gms && !data.in_omk);
    var vecDisabled = Boolean(!data.vector_cli_available || (data.protected_gms && !data.in_vector_scope));

    var controlsHtml =
      '<div>' +
        '<div class="vault-title-row" style="margin-block-end:8px">' +
          '<h3 class="card-title">' + escapeHtml(t('inspector.controlsTitle')) + '</h3>' +
          (!data.protected_gms ? vecRecBadge : '') +
        '</div>' +
        '<div class="toggle-list">' +
          '<label class="toggle-row' + (omkDisabled ? ' is-disabled' : '') + '">' +
            '<span class="toggle-copy"><strong>' + escapeHtml(t('inspector.ctrlOmkTitle')) + '</strong><small>' + escapeHtml(t('inspector.ctrlOmkDesc')) + '</small></span>' +
            '<input type="checkbox" id="insp-sw-omk" class="switch" role="switch"' + (data.in_omk ? ' checked' : '') + (omkDisabled ? ' disabled' : '') + '>' +
          '</label>' +
          '<label class="toggle-row' + (vecDisabled ? ' is-disabled' : '') + '">' +
            '<span class="toggle-copy"><strong>' + escapeHtml(t('inspector.ctrlVectorTitle')) + '</strong><small>' + escapeHtml(vecAdvice || t('inspector.ctrlVectorDesc')) + '</small></span>' +
            '<input type="checkbox" id="insp-sw-vector" class="switch switch-vector" role="switch"' + (data.in_vector_scope ? ' checked' : '') + (vecDisabled ? ' disabled' : '') + '>' +
          '</label>' +
        '</div>' +
      '</div>';

    var keysRows = '';
    if (Array.isArray(data.omk_keys) && data.omk_keys.length > 0) {
      keysRows =
        '<div class="keys-table-wrap"><table class="keys-table">' +
          '<thead><tr>' +
            '<th scope="col">' + escapeHtml(t('inspector.colAlias')) + '</th>' +
            '<th scope="col">' + escapeHtml(t('inspector.colAlgo')) + '</th>' +
            '<th scope="col">' + escapeHtml(t('inspector.colBits')) + '</th>' +
            '<th scope="col">' + escapeHtml(t('inspector.colFlags')) + '</th>' +
          '</tr></thead><tbody>' +
          data.omk_keys.map(function (k) {
            return (
              '<tr>' +
                '<td dir="ltr"><code>' + escapeHtml(k.alias || ('#' + k.id)) + '</code></td>' +
                '<td>' + escapeHtml(k.algorithm || 'UNKNOWN') + '</td>' +
                '<td>' + escapeHtml(k.key_size ? String(k.key_size) : '—') + '</td>' +
                '<td><span class="badge ' + (k.super_encrypted ? 'badge-warn' : 'badge-ok') + '">' +
                  escapeHtml(k.super_encrypted ? t('inspector.superEncrypted') : t('inspector.portable')) +
                '</span></td>' +
              '</tr>'
            );
          }).join('') +
        '</tbody></table></div>';
    } else {
      keysRows = '<p class="meta-text">' + escapeHtml(t('inspector.noOmkKeys')) + '</p>';
    }

    var hwKeysSection = '';
    if (Array.isArray(data.hw_keys) && data.hw_keys.length > 0) {
      hwKeysSection =
        '<div><h3 class="card-title" style="margin-block-end:8px">' + escapeHtml(t('inspector.hwKeysTable')) + '</h3>' +
        '<div class="keys-table-wrap"><table class="keys-table">' +
          '<thead><tr>' +
            '<th scope="col">' + escapeHtml(t('inspector.colAlias')) + '</th>' +
            '<th scope="col">' + escapeHtml(t('inspector.colAlgo')) + '</th>' +
            '<th scope="col">' + escapeHtml(t('inspector.colLevel')) + '</th>' +
            '<th scope="col">' + escapeHtml(t('inspector.colStatus')) + '</th>' +
          '</tr></thead><tbody>' +
          data.hw_keys.map(function (hk) {
            return (
              '<tr>' +
                '<td dir="ltr"><code>' + escapeHtml(hk.alias || ('#' + hk.id)) + '</code></td>' +
                '<td>' + escapeHtml((hk.algorithm || 'UNKNOWN') + (hk.key_size ? ' ' + hk.key_size : '')) + '</td>' +
                '<td><span class="badge ' + (hk.is_strongbox ? 'badge-danger' : 'badge-muted') + '">' +
                  escapeHtml(hk.is_strongbox ? t('inspector.levelStrongbox') : (hk.security_level === 'SOFTWARE' ? t('inspector.levelSoftware') : t('inspector.levelTee'))) +
                '</span></td>' +
                '<td><span class="badge ' + (hk.shadowed_by_omk ? 'badge-ok' : 'badge-warn') + '">' +
                  escapeHtml(hk.shadowed_by_omk ? t('inspector.statusShadowed') : t('inspector.statusActiveHw')) +
                '</span></td>' +
              '</tr>'
            );
          }).join('') +
        '</tbody></table></div></div>';
    }

    $('inspector-body').innerHTML =
      '<div class="callout ' + tone + '"><strong>' + readyTitle + '</strong><div style="margin-block-start:4px">' + escapeHtml(advice || '') + '</div></div>' +
      '<div class="inspector-stats">' +
        '<div class="stat-box"><span class="stat-box-val">' + escapeHtml(String(data.omk_key_count || 0)) + '</span><span class="stat-box-lbl">' + escapeHtml(t('inspector.statOmkKeys')) + '</span></div>' +
        '<div class="stat-box"><span class="stat-box-val" style="color:' + (hwActive > 0 ? 'var(--warn)' : 'var(--ok)') + '">' + escapeHtml(String(hwActive)) + '</span><span class="stat-box-lbl">' + escapeHtml(t('inspector.statHwKeys')) + '</span></div>' +
        '<div class="stat-box"><span class="stat-box-val">' + escapeHtml(String(data.account_count || 0)) + '</span><span class="stat-box-lbl">' + escapeHtml(t('inspector.statAccounts')) + '</span></div>' +
        '<div class="stat-box"><span class="stat-box-val">' + escapeHtml(data.in_vector_scope ? t('app.yes') : t('app.no')) + '</span><span class="stat-box-lbl">' + escapeHtml(t('inspector.statVector')) + '</span></div>' +
      '</div>' +
      controlsHtml +
      '<div class="dest-strip card-tonal"><span class="dest-strip-label">' + escapeHtml(t('inspector.ssaidLabel')) + '</span><code class="path-code" dir="ltr">' + escapeHtml(data.ssaid || t('app.none')) + '</code></div>' +
      '<div><h3 class="card-title" style="margin-block-end:8px">' + escapeHtml(t('inspector.omkKeysTable')) + '</h3>' + keysRows + '</div>' +
      hwKeysSection;

    var appEntry = state.apps.find(function (a) { return a.package === data.package; });
    var isSysApp = appEntry ? appEntry.is_system : (Number(data.uid || 0) < 10000);

    var footBtns = [];
    if (data.readiness === 'needs_regen' && !data.protected_gms && !isSysApp) {
      footBtns.push('<button type="button" class="btn btn-danger-ghost" id="btn-insp-clear-data">' + escapeHtml(t('inspector.clearDataBtn')) + '</button>');
    }
    footBtns.push('<button type="button" class="btn btn-primary" id="btn-insp-backup">' + escapeHtml(t('inspector.backupNowBtn')) + '</button>');
    $('inspector-footer').innerHTML = footBtns.join('');

    var swOmk = $('insp-sw-omk');
    if (swOmk) {
      swOmk.addEventListener('change', function () {
        var enable = swOmk.checked;
        swOmk.disabled = true;
        var op = enable ? API.omkAdd(data.package) : API.omkRemove(data.package);
        op.then(function (r) {
          if (r && r.ok) {
            showToast(enable ? t('omk.addedToast', { pkg: data.package }) : t('omk.removedToast', { pkg: data.package }), 'ok');
            openInspectorModal(data.package);
            if (state.loadedTabs.keyvault) loadKeyvault();
            if (state.loadedTabs.apps) loadApps(false);
          } else {
            showToast((r && (state.lang === 'ar' ? r.message_ar : r.message_en)) || (r && r.error) || 'Failed', 'error');
            swOmk.checked = !enable;
            swOmk.disabled = false;
          }
        }).catch(function (e) {
          showToast(e.message || 'Failed', 'error');
          swOmk.checked = !enable;
          swOmk.disabled = false;
        });
      });
    }

    var swVec = $('insp-sw-vector');
    if (swVec) {
      swVec.addEventListener('change', function () {
        var enable = swVec.checked;
        swVec.disabled = true;
        var op = enable ? API.vectorAdd(data.package) : API.vectorRemove(data.package);
        op.then(function (r) {
          if (r && r.ok) {
            showToast(enable ? t('omk.vectorAddedToast', { pkg: data.package }) : t('omk.vectorRemovedToast', { pkg: data.package }), 'ok');
            openInspectorModal(data.package);
            if (state.loadedTabs.keyvault) loadKeyvault();
            if (state.loadedTabs.apps) loadApps(false);
          } else {
            showToast((r && (state.lang === 'ar' ? r.message_ar : r.message_en)) || (r && r.error) || 'Failed', 'error');
            swVec.checked = !enable;
            swVec.disabled = false;
          }
        }).catch(function (e) {
          showToast(e.message || 'Failed', 'error');
          swVec.checked = !enable;
          swVec.disabled = false;
        });
      });
    }

    var clearBtn = $('btn-insp-clear-data');
    if (clearBtn) {
      clearBtn.addEventListener('click', function () {
        openConfirm(
          t('inspector.clearDataConfirmTitle', { pkg: data.package }),
          t('inspector.clearDataConfirmBody'),
          t('inspector.clearDataBtn'),
          true
        ).then(function (confirmed) {
          if (!confirmed) return;
          clearBtn.disabled = true;
          API.clearAppData(data.package).then(function (r) {
            if (r && r.ok) {
              showToast(t('inspector.clearDataDone', { pkg: data.package }), 'ok');
              openInspectorModal(data.package);
              if (state.loadedTabs.keyvault) loadKeyvault();
              if (state.loadedTabs.apps) loadApps(false);
            } else {
              showToast((r && (state.lang === 'ar' ? r.message_ar : r.message_en)) || (r && r.error) || 'Clear failed', 'error');
              clearBtn.disabled = false;
            }
          }).catch(function (e) {
            showToast(e.message || 'Clear failed', 'error');
            clearBtn.disabled = false;
          });
        });
      });
    }

    var bkBtn = $('btn-insp-backup');
    if (bkBtn) {
      bkBtn.addEventListener('click', function () {
        $('inspector-dialog').close();
        openBackupModal([data.package]);
      });
    }
  }

  /* ------------------------------------------------------------------------
     TAB 4: ASYNC JOBS (Chained 900ms Polling — Zero Poll Pileup!) & SETTINGS
     ------------------------------------------------------------------------ */
  function isJobActive(j) {
    return j && (j.state === 'running' || j.state === 'queued');
  }

  function upsertJob(jobObj) {
    if (!jobObj || !jobObj.job_id) return;
    var idx = state.jobs.findIndex(function (x) { return x.job_id === jobObj.job_id; });
    if (idx === -1) state.jobs.unshift(jobObj);
    else state.jobs[idx] = jobObj;
    if (jobObj.needs_reboot) updateRebootBanner(true);
  }

  function updateActiveJobIndicators() {
    var active = state.jobs.find(isJobActive);
    var pill = $('active-job-pill');
    var pillText = $('active-job-pill-text');
    var dot = $('nav-jobs-dot');
    if (active) {
      if (pill) pill.hidden = false;
      if (pillText) pillText.textContent = (active.progress || 0) + '%';
      if (dot) dot.hidden = false;
    } else {
      if (pill) pill.hidden = true;
      if (dot) dot.hidden = true;
    }
  }

  function trackJob(jobId) {
    state.pollingJobIds.add(jobId);
    schedulePollLoop(150);
  }

  // Strictly chained setTimeout (NEVER setInterval!) so at most 1 job-status is in flight
  function schedulePollLoop(delayMs) {
    if (state.pollTimerId) return;
    if (state.pollingJobIds.size === 0) return;

    state.pollTimerId = setTimeout(function () {
      state.pollTimerId = null;
      var ids = Array.from(state.pollingJobIds);
      if (ids.length === 0) return;

      var seq = Promise.resolve();
      ids.forEach(function (jid) {
        seq = seq.then(function () {
          return API.jobStatus(jid).then(function (st) {
            if (st && st.ok) {
              upsertJob(st);
              if (!isJobActive(st)) {
                state.pollingJobIds.delete(jid);
                // Refresh affected lists once job completes
                state.loadedTabs.restore = false;
                if (state.activeTab === 'restore') loadBackups();
                if (state.loadedTabs.apps) loadApps(false);
              }
            } else {
              state.pollingJobIds.delete(jid);
            }
          }).catch(function () {
            // Keep polling gracefully on transient timeout
          });
        });
      });

      seq.then(function () {
        updateActiveJobIndicators();
        if (state.activeTab === 'jobs') renderJobsList();
        if (state.pollingJobIds.size > 0) {
          schedulePollLoop(900);
        }
      });
    }, delayMs);
  }

  function loadJobs() {
    return API.jobList(30).then(function (res) {
      if (res && res.ok && Array.isArray(res.jobs)) {
        state.jobs = res.jobs;
        for (var i = 0; i < state.jobs.length; i++) {
          if (isJobActive(state.jobs[i])) {
            state.pollingJobIds.add(state.jobs[i].job_id);
          }
        }
      }
      state.loadedTabs.jobs = true;
      updateActiveJobIndicators();
      renderJobsList();
      if (state.pollingJobIds.size > 0) schedulePollLoop(900);
    }).catch(function () {});
  }

  function jobStateLabel(st) {
    if (st === 'queued') return t('jobs.stateQueued');
    if (st === 'running') return t('jobs.stateRunning');
    if (st === 'done') return t('jobs.stateDone');
    if (st === 'failed') return t('jobs.stateFailed');
    if (st === 'cancelled') return t('jobs.stateCancelled');
    return st || '—';
  }

  function jobBadgeClass(st) {
    if (st === 'done') return 'badge-ok';
    if (st === 'failed') return 'badge-danger';
    if (st === 'cancelled') return 'badge-warn';
    return 'badge-accent';
  }

  function renderJobsList() {
    var listEl = $('jobs-list');
    if (!listEl) return;
    if (!state.jobs || state.jobs.length === 0) {
      listEl.innerHTML =
        '<div class="empty-state"><h3>' + escapeHtml(t('jobs.emptyTitle')) + '</h3>' +
        '<p>' + escapeHtml(t('jobs.emptyBody')) + '</p></div>';
      return;
    }

    var frag = document.createDocumentFragment();
    for (var i = 0; i < state.jobs.length; i++) {
      var j = state.jobs[i];
      var active = isJobActive(j);
      var showLog = state.expandedJobLogs.has(j.job_id) || active;
      var pct = Math.max(0, Math.min(100, Number(j.progress || 0)));
      var typeLbl = j.type === 'restore' ? t('jobs.typeRestore') : t('jobs.typeBackup');

      var card = document.createElement('article');
      card.className = 'card job-card';
      card.setAttribute('role', 'listitem');
      card.innerHTML =
        '<div class="job-head">' +
          '<div class="job-title-wrap">' +
            '<strong>' + escapeHtml(typeLbl) + '</strong>' +
            '<code class="path-code" dir="ltr">' + escapeHtml(j.job_id) + '</code>' +
            '<span class="badge ' + jobBadgeClass(j.state) + '">' + escapeHtml(jobStateLabel(j.state)) + '</span>' +
          '</div>' +
          '<div class="inline-actions">' +
            (active ? '<button type="button" class="btn btn-danger btn-xs" data-action="cancel-job" data-job="' + escapeHtml(j.job_id) + '">' + escapeHtml(t('jobs.cancelJob')) + '</button>' : '') +
            '<button type="button" class="btn btn-ghost btn-xs" data-action="toggle-job-log" data-job="' + escapeHtml(j.job_id) + '">' + escapeHtml(showLog ? t('jobs.hideLogs') : t('jobs.showLogs')) + '</button>' +
          '</div>' +
        '</div>' +
        '<div class="progress-track" role="progressbar" aria-valuenow="' + pct + '" aria-valuemin="0" aria-valuemax="100">' +
          '<div class="progress-fill is-' + escapeHtml(j.state) + '" style="inline-size:' + pct + '%"></div>' +
        '</div>' +
        '<div class="job-meta-row">' +
          '<span>' + escapeHtml(t('jobs.progressItems', { done: j.done_items || 0, total: j.total_items || 0 })) + ' (' + pct + '%)</span>' +
          (j.current_item ? '<span>' + escapeHtml(t('jobs.currentItem', { item: '' }).trim()) + ' <bdi dir="ltr">' + escapeHtml(j.current_item) + '</bdi></span>' : '') +
        '</div>' +
        (j.error ? '<div class="callout callout-danger">' + escapeHtml(j.error) + '</div>' : '') +
        (showLog ? '<pre class="log-box">' + escapeHtml(j.log_tail || '...') + '</pre>' : '');

      frag.appendChild(card);
    }
    listEl.replaceChildren(frag);
  }

  function handleSaveSettings(e) {
    e.preventDefault();
    var patch = {
      backup_root: ($('set-backup-dir').value || '').trim() || '/sdcard/Download/VDKeyVault',
      compression: $('set-compression').value || 'zstd',
      keep_snapshots: Math.max(1, Math.min(50, Number($('set-keep-snapshots').value) || 5)),
      language: $('set-language').value || 'auto',
      theme: $('set-theme').value || 'auto'
    };
    var prevRoot = state.config.backup_root;
    state.config = Object.assign({}, state.config, patch);
    syncActiveFolderUI();
    applyTheme(patch.theme, false);
    setLanguage(patch.language, false);

    API.configSet(patch).then(function (res) {
      if (res && res.ok) {
        showToast(t('settings.savedToast'), 'ok');
        if (patch.backup_root !== prevRoot) {
          state.loadedTabs.restore = false;
          state.loadedTabs.keyvault = false;
          state.vaultStatus = null;
          if (state.loadedTabs.apps) loadApps(false);
        }
      } else {
        showToast((res && (res.message || res.error)) || 'Save failed', 'error');
      }
    }).catch(function (err) {
      showToast(err.message || 'Save failed', 'error');
    });
  }

  function handleRunSelfTest() {
    var btn = $('btn-run-selftest');
    var box = $('selftest-results');
    btn.disabled = true;
    box.hidden = false;
    box.innerHTML = '<div class="skeleton-card" style="block-size:44px"></div>';

    API.selfTest().then(function (res) {
      btn.disabled = false;
      var checks = (res && Array.isArray(res.checks)) ? res.checks : [];
      if (checks.length === 0) {
        box.innerHTML = '<div class="callout callout-warn">' + escapeHtml((res && res.error) || 'No diagnostics returned') + '</div>';
        return;
      }
      var allOk = checks.every(function (c) { return c.ok; });
      box.innerHTML =
        '<div class="callout ' + (allOk ? 'callout-ok' : 'callout-warn') + '">' +
          escapeHtml(allOk ? t('settings.selfTestPass') : t('settings.selfTestWarn')) +
        '</div>' +
        checks.map(function (c) {
          return (
            '<div class="diag-row">' +
              '<div><strong>' + escapeHtml(c.name) + '</strong><div class="meta-text">' + escapeHtml(c.detail || '') + '</div></div>' +
              '<span class="badge ' + (c.ok ? 'badge-ok' : 'badge-warn') + '">' + (c.ok ? 'OK' : 'WARN') + '</span>' +
            '</div>'
          );
        }).join('');
    }).catch(function (err) {
      btn.disabled = false;
      box.innerHTML = '<div class="callout callout-danger">' + escapeHtml(err.message || 'Self-test failed') + '</div>';
    });
  }

  /* ------------------------------------------------------------------------
     Event Wiring (Delegated for High Performance)
     ------------------------------------------------------------------------ */
  function bindEvents() {
    // Topbar language & theme toggles
    $('btn-lang-toggle').addEventListener('click', function () {
      var next = state.lang === 'ar' ? 'en' : 'ar';
      setLanguage(next, true);
    });
    $('btn-theme-toggle').addEventListener('click', toggleThemeQuick);
    $('active-job-pill').addEventListener('click', function () { switchTab('jobs'); });

    // Cross-tab theme sync
    global.addEventListener('storage', function (e) {
      if (e.key === 'vdkv_theme') applyTheme(e.newValue || 'auto', false);
    });

    // Global Reboot Banner + Discard Staged Restore
    $('btn-clear-staging').addEventListener('click', function () {
      openConfirm(
        t('banner.discardConfirmTitle'),
        t('banner.discardConfirmBody'),
        t('banner.discardBtn'),
        true
      ).then(function (ok) {
        if (!ok) return;
        API.clearStaging().then(function (res) {
          if (res && res.ok) {
            updateRebootBanner(false);
            showToast(t('banner.discardDone'), 'ok');
          } else {
            showToast((res && res.error) || 'Clear staging failed', 'error');
          }
        }).catch(function (err) {
          showToast(err.message || 'Clear staging failed', 'error');
        });
      });
    });

    $('btn-reboot-now').addEventListener('click', function () {
      openConfirm(
        t('banner.rebootConfirmTitle'),
        t('banner.rebootConfirmBody'),
        t('banner.rebootConfirmAction'),
        true
      ).then(function (ok) {
        if (!ok) return;
        API.reboot().then(function (res) {
          if (res && res.ok) {
            updateRebootBanner(false);
            showToast(t('banner.rebootTriggered'), 'ok');
          } else {
            showToast((res && res.error) || 'Reboot failed', 'error');
          }
        }).catch(function (err) {
          showToast(err.message || 'Reboot failed', 'error');
        });
      });
    });

    // Bottom Navigation
    var navBtns = document.querySelectorAll('.nav-item');
    for (var i = 0; i < navBtns.length; i++) {
      navBtns[i].addEventListener('click', function () {
        switchTab(this.getAttribute('data-nav'));
      });
    }

    // Tab 1 controls
    $('btn-apps-change-folder').addEventListener('click', function () { openFolderPicker('active'); });
    $('btn-backup-modal-folder').addEventListener('click', function () { openFolderPicker('backup-modal'); });

    var onAppsSearch = debounce(function () {
      state.appsQuery = $('apps-search').value || '';
      $('apps-search-clear').hidden = !state.appsQuery;
      renderAppsList();
    }, 150);
    $('apps-search').addEventListener('input', onAppsSearch);
    $('apps-search-clear').addEventListener('click', function () {
      $('apps-search').value = '';
      state.appsQuery = '';
      this.hidden = true;
      renderAppsList();
    });

    var filterChips = document.querySelectorAll('.filter-chip[data-filter]');
    for (var f = 0; f < filterChips.length; f++) {
      filterChips[f].addEventListener('click', function () {
        state.appsFilter = this.getAttribute('data-filter');
        for (var k = 0; k < filterChips.length; k++) {
          filterChips[k].setAttribute('aria-pressed', filterChips[k] === this ? 'true' : 'false');
        }
        renderAppsList();
      });
    }

    $('btn-select-all').addEventListener('click', function () {
      getFilteredApps().forEach(function (a) { state.selectedPkgs.add(a.package); });
      renderAppsList();
    });
    $('btn-clear-selection').addEventListener('click', function () {
      state.selectedPkgs.clear();
      renderAppsList();
    });
    $('btn-apps-refresh').addEventListener('click', function () { loadApps(true); });
    $('btn-backup-selected').addEventListener('click', function () {
      openBackupModal(Array.from(state.selectedPkgs));
    });
    $('btn-confirm-backup').addEventListener('click', submitBackupJob);

    // Delegated clicks inside Tab 1 apps list
    $('apps-list').addEventListener('click', function (e) {
      var btn = e.target.closest('[data-action]');
      if (!btn) return;
      var act = btn.getAttribute('data-action');
      var pkg = btn.getAttribute('data-pkg');
      if (act === 'inspect-app') openInspectorModal(pkg);
      else if (act === 'quick-backup') openBackupModal([pkg]);
    });
    $('apps-list').addEventListener('change', function (e) {
      var cb = e.target;
      if (cb && cb.getAttribute('data-action') === 'select-app') {
        var pkg = cb.getAttribute('data-pkg');
        if (cb.checked) state.selectedPkgs.add(pkg);
        else state.selectedPkgs.delete(pkg);
        var card = cb.closest('.app-card');
        if (card) card.classList.toggle('is-selected', cb.checked);
        updateSelectionUI();
      }
    });

    // Tab 2 controls
    $('btn-open-folder-picker').addEventListener('click', function () { openFolderPicker('active'); });
    $('btn-restore-rescan').addEventListener('click', loadBackups);
    $('restore-search').addEventListener('input', debounce(function () {
      state.restoreQuery = $('restore-search').value || '';
      renderBackupsList();
    }, 150));

    $('restore-list').addEventListener('click', function (e) {
      var el = e.target.closest('[data-action]');
      if (!el) return;
      var act = el.getAttribute('data-action');
      var pkg = el.getAttribute('data-pkg');
      var snap = el.getAttribute('data-snap');
      if (act === 'toggle-group') {
        if (state.expandedPkgs.has(pkg)) state.expandedPkgs.delete(pkg);
        else state.expandedPkgs.add(pkg);
        renderBackupsList();
      } else if (act === 'open-restore') {
        openRestoreModal(pkg, snap);
      } else if (act === 'verify-snap') {
        handleVerifySnapshot(pkg, snap);
      } else if (act === 'delete-snap') {
        handleDeleteSnapshot(pkg, snap);
      }
    });
    $('restore-list').addEventListener('change', function (e) {
      var cb = e.target;
      if (cb && cb.getAttribute('data-action') === 'select-restore-app') {
        var pkg = cb.getAttribute('data-pkg');
        if (cb.checked) state.selectedRestorePkgs.add(pkg);
        else state.selectedRestorePkgs.delete(pkg);
        var card = cb.closest('.backup-group-card');
        if (card) card.classList.toggle('is-selected', cb.checked);
        updateRestoreSelectionUI();
      }
    });
    $('btn-restore-select-all').addEventListener('click', function () {
      getFilteredBackupGroups().forEach(function (g) { state.selectedRestorePkgs.add(g.package); });
      renderBackupsList();
    });
    $('btn-restore-clear-sel').addEventListener('click', function () {
      state.selectedRestorePkgs.clear();
      renderBackupsList();
    });
    $('btn-restore-selected').addEventListener('click', function () {
      openBatchRestoreModal(Array.from(state.selectedRestorePkgs));
    });
    $('btn-confirm-restore').addEventListener('click', submitRestoreJob);

    // Folder Picker Modal
    $('folder-jump-form').addEventListener('submit', function (e) {
      e.preventDefault();
      var p = ($('folder-path-input').value || '').trim();
      if (p) browseFolderTo(p);
    });
    $('folder-dialog').addEventListener('click', function (e) {
      var btn = e.target.closest('[data-action="folder-go"]');
      if (btn) browseFolderTo(btn.getAttribute('data-path'));
    });
    $('btn-folder-select').addEventListener('click', applySelectedFolder);
    $('btn-folder-bookmark-toggle').addEventListener('click', toggleCurrentFolderBookmark);

    // Tab 3 KeyVault / OMK
    $('btn-omk-refresh').addEventListener('click', loadKeyvault);
    $('omk-scoop-search').addEventListener('input', debounce(function () {
      state.omkScoopQuery = $('omk-scoop-search').value || '';
      renderOmkScoopList();
    }, 150));

    var omkFilterChips = document.querySelectorAll('.filter-chip[data-omk-filter]');
    for (var okf = 0; okf < omkFilterChips.length; okf++) {
      omkFilterChips[okf].addEventListener('click', function () {
        state.omkScoopFilter = this.getAttribute('data-omk-filter') || 'all';
        for (var j = 0; j < omkFilterChips.length; j++) {
          omkFilterChips[j].setAttribute('aria-pressed', omkFilterChips[j] === this ? 'true' : 'false');
        }
        renderOmkScoopList();
      });
    }

    $('omk-scoop-list').addEventListener('click', function (e) {
      var btn = e.target.closest('[data-action="inspect-app"]');
      if (btn) openInspectorModal(btn.getAttribute('data-pkg'));
    });
    $('omk-scoop-list').addEventListener('change', function (e) {
      var sw = e.target;
      if (!sw) return;
      var act = sw.getAttribute('data-action');
      if (act === 'toggle-omk') {
        handleOmkToggle(sw.getAttribute('data-pkg'), sw.checked);
      } else if (act === 'toggle-vector') {
        handleVectorToggle(sw.getAttribute('data-pkg'), sw.checked);
      }
    });

    $('btn-omk-hot-reload').addEventListener('click', function () {
      API.omkReload('injector').then(function (r) {
        if (r && r.ok) showToast(t('omk.hotReloadDone'), 'ok');
        else showToast((r && r.error) || 'Hot-reload failed', 'error');
      }).catch(function (err) { showToast(err.message, 'error'); });
    });

    $('btn-omk-backup-vault').addEventListener('click', function () {
      var btn = this;
      btn.disabled = true;
      API.vaultBackup(state.config.backup_root).then(function (r) {
        btn.disabled = false;
        if (r && r.ok) {
          showToast(t('omk.vaultBackupDone', { path: r.vault_dir || (state.config.backup_root + '/_omk_vault') }), 'ok');
          API.vaultStatus(state.config.backup_root).then(function (vs) {
            if (vs && vs.ok) {
              state.vaultStatus = vs;
              renderVaultSyncStatus();
            }
          }).catch(function () {});
        } else {
          showToast((r && (r.message || r.error)) || 'Vault backup failed', 'error');
        }
      }).catch(function (err) {
        btn.disabled = false;
        showToast(err.message || 'Vault backup failed', 'error');
      });
    });

    $('btn-omk-restore-vault').addEventListener('click', function () {
      var btn = this;
      openConfirm(t('omk.vaultRestoreTitle'), t('omk.vaultRestoreBody'), t('app.confirm'), true).then(function (ok) {
        if (!ok) return;
        btn.disabled = true;
        API.vaultRestore(state.config.backup_root).then(function (r) {
          btn.disabled = false;
          if (r && r.ok) {
            if (r.needs_reboot) updateRebootBanner(true);
            showToast(t('omk.vaultRestoreDone'), 'ok');
            loadKeyvault();
            if (state.loadedTabs.apps) loadApps(false);
          } else {
            showToast((r && (r.message || r.error)) || 'Vault restore failed', 'error');
          }
        }).catch(function (err) {
          btn.disabled = false;
          showToast(err.message || 'Vault restore failed', 'error');
        });
      });
    });

    // Tab 4 Jobs & Settings
    $('btn-jobs-refresh').addEventListener('click', loadJobs);
    $('jobs-list').addEventListener('click', function (e) {
      var btn = e.target.closest('[data-action]');
      if (!btn) return;
      var act = btn.getAttribute('data-action');
      var jid = btn.getAttribute('data-job');
      if (act === 'toggle-job-log') {
        if (state.expandedJobLogs.has(jid)) state.expandedJobLogs.delete(jid);
        else state.expandedJobLogs.add(jid);
        renderJobsList();
      } else if (act === 'cancel-job') {
        btn.disabled = true;
        API.jobCancel(jid).then(function (r) {
          if (r && r.ok) {
            showToast(t('jobs.cancelledToast', { id: jid }), 'ok');
            loadJobs();
          } else {
            showToast((r && r.error) || 'Cancel failed', 'error');
            btn.disabled = false;
          }
        }).catch(function (err) {
          showToast(err.message || 'Cancel failed', 'error');
          btn.disabled = false;
        });
      }
    });

    $('btn-settings-browse').addEventListener('click', function () { openFolderPicker('settings'); });
    $('settings-form').addEventListener('submit', handleSaveSettings);
    $('btn-run-selftest').addEventListener('click', handleRunSelfTest);
  }

  /* ------------------------------------------------------------------------
     Lightweight Boot Sequence (Zero Boot Storm — only essential calls!)
     ------------------------------------------------------------------------ */
  function boot() {
    initDialogSupport();
    bindEvents();

    // 1. Apply locally persisted theme & language immediately
    var localLang = null;
    var localTheme = null;
    try {
      localLang = localStorage.getItem('vdkv_lang');
      localTheme = localStorage.getItem('vdkv_theme');
    } catch (_) {}

    applyTheme(localTheme || 'auto', false);

    setLanguage(localLang || 'auto', false).then(function () {
      // 2. Single lightweight config fetch (then lazy-load Tab 1 + lightweight ping)
      return API.configGet().catch(function () { return null; });
    }).then(function (cfgRes) {
      if (cfgRes && cfgRes.ok) {
        var cfg = cfgRes.config || cfgRes;
        state.config = Object.assign({}, state.config, {
          backup_root: cfg.backup_root || state.config.backup_root,
          favorites: Array.isArray(cfg.favorites) ? cfg.favorites : state.config.favorites,
          compression: cfg.compression || state.config.compression,
          keep_snapshots: cfg.keep_snapshots != null ? cfg.keep_snapshots : state.config.keep_snapshots,
          language: cfg.language || 'auto',
          theme: cfg.theme || 'auto'
        });
        if (!localTheme && cfg.theme && cfg.theme !== 'auto') applyTheme(cfg.theme, false);
        if (!localLang && cfg.language && cfg.language !== 'auto') setLanguage(cfg.language, false);
      }
      syncSettingsForm();
      updateEnvPill();

      // 3. Load initial active tab (Tab 1: Apps) + check pending reboot / active jobs lightly
      switchTab('apps');
      API.ping().then(function (p) {
        if (p && p.ok && typeof p.pending_reboot === 'boolean') updateRebootBanner(p.pending_reboot);
      }).catch(function () {});
      API.jobList(10).then(function (jl) {
        if (jl && jl.ok && Array.isArray(jl.jobs)) {
          state.jobs = jl.jobs;
          for (var i = 0; i < state.jobs.length; i++) {
            if (isJobActive(state.jobs[i])) state.pollingJobIds.add(state.jobs[i].job_id);
          }
          updateActiveJobIndicators();
          if (state.pollingJobIds.size > 0) schedulePollLoop(900);
        }
      }).catch(function () {});
    });
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', boot);
  } else {
    boot();
  }
})(window);
