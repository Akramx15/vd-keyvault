# How to Make ANY App Survive Format Data & ROM Changes
# الدليل العملي الكامل: كيف تجعل أي تطبيق ينجو من Format Data وتغيير الروم

> **English & العربية Bilingual Playbook** · Proven on **Android 14–17 (API 34–37)** with **KernelSU / KernelSU Next + Vector (LSPosed) + OhMyKeymint + VD-KeyVault**
> Jump to: [English Playbook](#english-playbook) · [الدليل العربي الكامل](#arabic-playbook) · [Troubleshooting / حل المشاكل](#troubleshooting) · [Interactive Website & Checklist](https://akramx15.github.io/vd-keyvault/)

---

<a id="english-playbook"></a>
## Part 1: English Playbook

### 1. Why Standard Backups Break After Format Data (The 5 Pillars of App Survival)

When you wipe `/data` (`Format Data`) or flash a new ROM, restoring only the APK and `/data/data/<pkg>` is **no longer enough** for modern Android apps (banking, ride-hailing, encrypted messengers, 2FA, food delivery, or apps using Jetpack `EncryptedSharedPreferences` / `Tink`). Even with root, standard backups break for **five distinct reasons**:

| # | Pillar | What Breaks on Format / ROM Change | How VD-KeyVault Solves It |
|---|---|---|---|
| **1** | **APK + Split APKs** | Play Store installs base + ABI/DPI/lang splits; `pm install-multiple` fails on Android 17. | Archives all splits and installs via staged `pm install-create -r -S` → `install-write` → `install-commit`. |
| **2** | **Private & External Data** | Restoring `/data/data/<pkg>` without `no_backup/`, wrong UID ownership, broken `lib` symlink, or missing SELinux contexts crashes apps immediately. | GNU `tar` preserves `no_backup/` (excludes volatile `cache`/`code_cache` and `lib` symlink), sets `chown -R new_uid:new_uid`, runs `restorecon -R`, and optionally backs up `/data/user_de/0/<pkg>` and `/sdcard/Android/{data,obb}/<pkg>`. |
| **3** | **AndroidKeyStore (`TEE` / `StrongBox`)** | Keys stored in hardware TEE / Samsung eSE StrongBox are bound to a hardware-derived key (`HUK`) + per-install `UID` + lock-screen `LSKF` SuperEncryption. They **cannot** be exported after creation. | **OhMyKeymint** replaces hardware key wrapping with a portable software seed (`root_kek_seed` in `config.toml`), **Portable Keystore (Vector)** strips `StrongBox` & `UnlockedDeviceRequired`, and **VD-KeyVault** exports app rows from `omk/data/keymaster.db`, remaps `namespace = new_uid`, and syncs cross-format `boot_level_key`. |
| **4** | **AccountManager (`CE` + `DE`)** | Many apps store OAuth tokens and session metadata in Android's system AccountManager (`/data/system_ce/0/accounts_ce.db` & `/data/system_de/0/accounts_de.db`), outside `/data/data/<pkg>`. | Discovers authenticator types via `dumpsys account`, exports all 5 tables (`accounts`, `authtokens`, `extras`, `grants`, `visibility`), merges with aligned `_id` across CE & DE, and remaps `grants.uid` to `new_uid`. |
| **5** | **Per-App `SSAID` (Android ID)** | Android generates a new random 64-bit `SSAID` per app on every clean install; apps bind device tokens to `Settings.Secure.ANDROID_ID`. Android 12–17 stores it in **ABX binary XML**, and Android 17 uses **two root elements** (`<settings>...</settings>` + `<namespaceHashes />`). | Decodes via standalone `abx2xml`, updates/inserts `<setting name="<new_uid>" value="<old_ssaid>" package="<pkg>" />`, **preserves `<namespaceHashes />` untouched**, re-encodes via `xml2abx`, and applies atomically in `post-fs-data.d`. |

> **Critical Rule:** Hardware TEE / StrongBox keys created **before** onboarding an app into OhMyKeymint + Vector **cannot be extracted retroactively**. You must add the app to OhMyKeymint + Vector **first**, then clear its data (or reinstall) and sign in **once** so all future keys are created inside OhMyKeymint.

---

### 2. Prerequisites & Ecosystem Stack

Install these components once on your arm64-v8a Android 12–17 device:

1. **Root Manager with WebUI:** KernelSU / KernelSU Next / APatch / Magisk (+ WebUIX/MMRL if on Magisk).
2. **OhMyKeymint v1.3.0+** (`qwq233/OhMyKeymint`): standalone software KeyMint module stored at `/data/misc/keystore/omk/`.
3. **Vector (LSPosed / libxposed API 102)** with CLI at `/data/adb/lspd/cli` (for automatic scope sync).
4. **VD-KeyVault v1.0.1** (`VD-KeyVault-v1.0.1-arm64-v8a.zip`): flash in your root manager and reboot.
5. **Portable Keystore Vector APK** (`com.akram.portablekeystore`): bundled inside VD-KeyVault at:
   ```sh
   /data/adb/modules/vd_keyvault/extras/PortableKeystore.apk
   ```
   Install it (`pm install -r /data/adb/modules/vd_keyvault/extras/PortableKeystore.apk`) and enable it in **Vector Manager**.
   - **Never** add `System Framework` (`android`) or `com.android.systemui` to Portable Keystore's Vector scope (the module also refuses them in code).

---

### 3. Coexisting Safely with Evolution X Built-In PIF & TrickyStore

Custom ROMs like **Evolution X** ship built-in Play Integrity Fix (PIF) and/or TrickyStore attestation hooks targeting Google Play Services. If `com.google.android.gms`, `com.google.android.gsf`, or `com.android.vending` are accidentally placed in OhMyKeymint's `injector.toml` `scoop`:

- OhMyKeymint intercepts GMS Keystore calls instead of your ROM's TEE / TrickyStore pipeline.
- Play Integrity (`MEETS_STRONG_INTEGRITY` / `MEETS_DEVICE_INTEGRITY`) or Google Wallet attestation can break.

**How VD-KeyVault protects you automatically:**

- **Hard Safety Shield (`EvoX PIF / TrickyStore Shield`):** `common/vdkv-omk.sh` (`omk_add`) and the WebUI **App Scoop Manager** automatically **block** `com.google.android.gms`, `com.google.android.gsf`, and `com.android.vending` (returning exit code `2`, `blocked: true`).
- The **OMK Keys** health dashboard continuously checks `/data/misc/keystore/omk/injector.toml` and lights up a warning badge (`Check GMS!`) if any protected Google package was added externally.
- **Best practice:** Put ONLY your chosen user apps (ride-hailing, messaging, banking, 2FA, etc.) in OhMyKeymint `scoop` + Vector `PortableKeystore` scope. Leave GMS/GSF/Play Store strictly to your ROM's PIF / TrickyStore stack.

---

### 4. Step-by-Step: Onboarding ANY New App for Format Survival

Follow these 5 steps once per app — you can do 100% of them inside the **VD-KeyVault WebUI**:

#### Step 1 — Add the App to OhMyKeymint + Vector
1. Open **VD-KeyVault WebUI** from KernelSU / APatch Manager.
2. Go to the **OMK Keys** tab (`مفاتيح OMK`).
3. Verify the Health Dashboard shows:
   - **OhMyKeymint Daemon:** `Active` (`crash_count: 0`)
   - **OMK Injector:** `Active` / `Injected`
   - **Vector / Portable Keystore:** `Enabled`
   - **EvoX PIF / TrickyStore Shield:** `Protected`
4. Search for your target app under **App Scoop & Vector Manager** and toggle **OMK** **ON**.
   - VD-KeyVault writes a valid quoted TOML entry to `/data/misc/keystore/omk/injector.toml` and triggers **zero-reboot hot reload** — with **zero app-process injection**.
   - **Vector (StrongBox Strip)** is now an **independent per-app toggle** (OFF by default). Only enable Vector if **Inspect** detects `StrongBox` or `LSKF-Bound` keys for that app.

#### Step 2 — Regenerate App Keys Inside OhMyKeymint (One-Time Fresh Login)
1. Open Android **App Info** for the target app → **Force Stop** → **Clear Storage / Clear Data**.
   *(Skip if this is a brand-new install you haven't opened yet.)*
2. Open the app and log in normally (complete OTP/PIN/biometric setup if used).
3. Close the app after confirming it is logged in and working.

#### Step 3 — Verify Readiness with the Keystore Inspector
1. In **VD-KeyVault WebUI**, go to **Backup** (or **OMK Keys**) and tap **Inspect** (`فحص`) on the app.
2. Check every metric in the **Keystore & Portability Inspector** modal:
   - **Readiness Banner:** Must be green — **`Ready for Format & ROM Change`** (`ready`).
   - **OMK Keys:** `> 0` (table lists key alias, algorithm `AES`/`EC`/`RSA`/`HMAC`, bit size, and **`Portable`** — NOT `LSKF-Bound`).
   - **HW TEE Keys:** `0` (if `> 0`, the app still holds old hardware keys — repeat Step 2).
   - **Vector Scope:** `Yes` / `Enabled`.
   - **SSAID:** 16-char hex value detected.
   - **Accounts:** Shows any registered `AccountManager` accounts owned by this app.

#### Step 4 — Back Up the OMK Master Vault & App Snapshot
1. In **OMK Keys**, tap **Backup OMK Master Vault**.
   - This saves `<backup_root>/_omk_vault/` containing:
     - `config.toml` (holds `root_kek_seed` and `kak_seed` — **keep strictly private!**)
     - `injector.toml`
     - `keybox.xml`
     - `keymint.dat`
     - `omk_system_keys.sqlite` (system rows `namespace < 10000`, including **`boot_level_key`**, `USER_SUPER_KEY`, and `USER_SCREEN_LOCK_BOUND_*`)
     - `vault_meta.json`
2. Go to **Backup** tab, select the app(s), tap **Backup Selected**, and confirm:
   - **Snapshot Mode:** `New Snapshot (Keep Old)` (add an optional tag like `before-rom-flash`).
   - **Parts checked:** `APK (incl. Split APKs)`, `App Data (CE)`, `Keystore (OhMyKeymint)`, `AccountManager`, `SSAID` (plus `External Data / OBB` and `Device-Protected (DE)` if the app stores media/files there).
   - **Compression:** `Zstd (Fast)`.
3. Tap **Start Backup Job**. Watch live progress in **Jobs** until `Completed`.

#### Step 5 — Optional Dry-Run Proof (Before You Ever Format!)
Want 100% proof before wiping your phone?
1. Uninstall the app (`pm uninstall <pkg>`) — this destroys its UID, SSAID, `/data/data`, and Keystore entries just like a format.
2. Open **VD-KeyVault → Restore**, pick the snapshot, enable **APK + Data + Keystore + AccountManager + SSAID**, and tap **Start Restore Job**.
3. Tap **Reboot Now** on the post-restore banner.
4. After reboot, launch the app. If it opens already logged in with zero `AEADBadTagException` or `ErrorCode(-30)` errors, **your app is proven format-proof!**

---

### 5. Cross-Format `boot_level_key` & Full Format Data / New ROM Recovery Playbook

#### Why Cross-Format Restore Fails Without `boot_level_key` Sync
After a full Format Data or clean ROM flash, installing OhMyKeymint generates a **brand-new** `config.toml` (`root_kek_seed`) and a fresh `keymaster.db` whose system `boot_level_key` (`namespace = 1017`) is encrypted under the **new** seed.

If you blindly overwrite `config.toml` with your old backup seed while keeping the fresh ROM's `keymaster.db`, OhMyKeymint crashes on boot with **`INVALID_KEY_BLOB`** and increments `crash_count`!

**How VD-KeyVault solves this automatically:**
- Whenever VD-KeyVault detects that the live `config.toml` differs from `_omk_vault/config.toml` (`cross_format = true`), `common/vdkv-keyvault.sh` automatically:
  1. Restores `config.toml`, `injector.toml`, `keybox.xml`, and `data/keymint.dat` with exact `1017:1017` ownership & `keystore_data_file` SELinux context.
  2. Seeds the staged `keymaster.db` from `_omk_vault/omk_system_keys.sqlite` (matching `boot_level_key` + `USER_SUPER_KEY` encrypted with the backup's `root_kek_seed`!).
  3. Clears `/data/misc/keystore/omk/crash_count`.
  4. Merges every restored app's key rows with fresh 62-bit `keyentry.id`, remapped `namespace = new_uid`, and auto-increment `blobmetadata.id`.
  5. Writes the self-deleting early-boot script `/data/adb/post-fs-data.d/99-vdkv-apply.sh` so `keymaster.db`, `accounts_de.db`, and `settings_ssaid.xml` swap atomically **before** OhMyKeymint's `service.sh` and **before** Android's `AccountManager` / `SettingsProvider` start!

#### Exact Post-Format / New ROM Restore Sequence

1. **Before wiping:** Copy your entire backup directory (e.g. `/sdcard/Download/VDKeyVault/` — including `_omk_vault/` and all `<pkg>/<snapshot>/` folders) to your PC or USB-OTG drive.
2. **Flash new ROM & Format Data**, complete Android initial setup, and set your lock screen PIN/pattern.
3. **Install core root stack** (in order):
   - Root Manager (**KernelSU / KernelSU Next / APatch / Magisk**)
   - **Vector (LSPosed)** module
   - **OhMyKeymint v1.3.0+** module
   - **VD-KeyVault v1.0.1** module
   - Reboot once so OhMyKeymint initializes `/data/misc/keystore/omk/`.
4. **Install Portable Keystore Vector APK:**
   ```sh
   pm install -r /data/adb/modules/vd_keyvault/extras/PortableKeystore.apk
   ```
   Enable **Portable Keystore** in Vector Manager.
5. **Copy your backup folder back** to the phone (e.g. `/sdcard/Download/VDKeyVault`).
6. **Open VD-KeyVault WebUI → Restore → Browse Folders** and select your restored backup folder (`Use This Folder`).
7. **Restore Master OMK Vault first** (optional if restoring apps with Keystore enabled — `restore-app` also triggers cross-format vault sync automatically, or run **OMK Keys → Restore OMK Master Vault** explicitly).
8. **Restore your apps** (select all apps or restore one by one with `APK + Data + Keystore + AccountManager + SSAID`).
   - VD-KeyVault supports **multi-app staging accumulation**: restoring 10 apps before reboot merges all 10 apps' keys, accounts, and SSAIDs into the same staged `keymaster.db`, `accounts_de.db`, and `settings_ssaid.xml`!
9. **Reboot once** via the **Reboot Now** banner.
10. **Verify early-boot apply log** (optional via SSH/terminal):
    ```sh
    cat /data/local/tmp/vdkv_apply.log
    ```
    Open your apps — sessions, encrypted local databases, AccountManager logins, and SSAIDs are intact!

---

### 6. Neo Backup (`Hf`) Compatibility & Migration

Already have years of backups in `/sdcard/Download/Hf` (or any Neo Backup v8 directory)?

- In **VD-KeyVault → Restore → Browse Folders**, navigate to `/sdcard/Download/Hf` (it is already in your default Favorites!).
- VD-KeyVault automatically detects `format = "neobackup"` (reading both sibling `<snap_id>.properties` JSON metadata and inside-directory `.properties`) alongside `base.apk`, `split_*.apk`, `data.tar.zst`, `device_protected_files.tar.zst`, `external_files.tar.zst`, and `media_files.tar.zst`.
- Tap any Neo Backup snapshot to restore its Split APKs (via Android 17-safe `pm install-create/write/commit`), App Data, DE, and External files directly — **without needing Neo Backup installed**.
- **Important limitation of Neo Backup files:** Legacy Neo Backup archives do **not** contain OhMyKeymint Keystore rows or AccountManager CE/DE databases. After restoring an app from Neo Backup, onboard it into OhMyKeymint (Section 4) and take a fresh **VD-KeyVault** snapshot so future formats preserve its Keystore too!

---

<a id="arabic-playbook"></a>
## الجزء الثاني: الدليل العملي الكامل بالعربية

### 1. لماذا تفشل النسخ الاحتياطية العادية بعد Format Data؟ (الركائز الخمس للنجاة)

عند عمل **Format Data** أو الانتقال لروم جديد، استعادة ملف `APK` ومجلد `/data/data/<pkg>` وحده **لم يعد كافياً** لتطبيقات أندرويد الحديثة (مثل تطبيقات التوصيل، البنوك، المحادثات المشفّرة، وتطبيقات المصادقة). لنجاة التطبيق بالكامل دون تسجيل دخول جديد، يجب حفظ **5 عناصر معاً**:

1. **ملفات `APK` و `Split APKs`:**
   - تطبيقات Play Store مقسمة إلى `base.apk` + عدة ملفات `split_*.apk`.
   - الأمر القديم `pm install-multiple` يفشل على Android 17؛ لذلك يستخدم VD-KeyVault جلسات التثبيت الرسمية (`pm install-create -r -S` ← `install-write` ← `install-commit`).
2. **بيانات التطبيق الخاصة والخارجية (`/data/data` + `DE` + `External`):**
   - يحتفظ VD-KeyVault بمجلد `no_backup/` الحساس ويستثني فقط `cache` و `code_cache` ورابط `lib`، ويعيد تعيين الملكية `chown -R new_uid:new_uid` وسياقات `restorecon -R` تلقائياً.
3. **مفاتيح `AndroidKeyStore` عبر `OhMyKeymint` + `Portable Keystore (Vector)`:**
   - الوضع الافتراضي في أندرويد يخزّن مفاتيح التشفير داخل شريحة الهاردوير (`TEE` / `StrongBox eSE`) مربوطة بمفتاح عتادي (`HUK`) و `UID` التثبيت وقفل الشاشة (`LSKF`)، ولا يمكن استخراجها أبداً بعد الفرمتة.
   - يحل **OhMyKeymint** هذه المشكلة بتشفير المفاتيح ببذرة برمجية قابلة للنقل (`root_kek_seed` في `config.toml`)، بينما يقوم موديول **Portable Keystore** (في Vector) بإخفاء `StrongBox` وإلغاء `setUnlockedDeviceRequired(true)` حتى لا تتقيد المفاتيح بقفل الشاشة، ثم يقوم **VD-KeyVault** بتصدير صفوف التطبيق من `keymaster.db` وإعادة ربط `namespace` إلى الـ `new_uid` الجديد تلقائياً.
4. **حسابات `AccountManager` (`CE` + `DE`):**
   - كثير من التطبيقات تحفظ التوكنات وجلسة الحساب في قواعد نظام أندرويد `/data/system_ce/0/accounts_ce.db` و `/data/system_de/0/accounts_de.db`.
   - يكتشف VD-KeyVault نوع الحساب تلقائياً عبر `dumpsys account`، وينسخ الجداول الخمسة ويدمجها بتطابق `_id` بين `CE` و `DE` مع تحديث `grants.uid` للـ `new_uid`.
5. **معرّف `SSAID` بصيغة `ABX` لأندرويد 14–17:**
   - يتغير `ANDROID_ID` مع كل تثبيت نظيف. ملف `/data/system/users/0/settings_ssaid.xml` مشفر بصيغة `ABX` الثنائية ويحتوي في أندرويد 17 على عنصرين جذريين (`<settings>...</settings>` يليه `<namespaceHashes />`).
   - يفك VD-KeyVault ترميزه عبر `abx2xml` المدمج، يحدّث الـ `SSAID` والـ `new_uid` **مع الحفاظ الكامل على `<namespaceHashes />`**، ثم يعيد ترميزه بـ `xml2abx` ويطبّقه بأمان في `post-fs-data.d`.

> **قاعدة ذهبية لا تُنسى:** أي مفتاح تم إنشاؤه داخل الهاردوير `TEE` **قبل** إضافة التطبيق إلى `OhMyKeymint` و `Vector` لا يمكن استخراجه بأثر رجعي. يجب إضافة التطبيق أولاً ثم **مسح بياناته وتسجيل الدخول مرة واحدة فقط** حتى يُنشئ مفاتيحه الجديدة داخل `OhMyKeymint`.

---

### 2. خطوة بخطوة: تجهيز أي تطبيق جديد ليكون جاهزاً للفرمتة (من داخل WebUI فقط!)

#### الخطوة 1: إضافة التطبيق إلى `OhMyKeymint` و `Vector`
1. افتح واجهة **VD-KeyVault WebUI** من KernelSU / APatch Manager.
2. انتقل إلى تبويب **مفاتيح OMK** (`OMK Keys`).
3. تأكد أن لوحة الحالة تعرض:
   - **خدمة OhMyKeymint:** `نشط` (`مرات التعطل: 0`)
   - **حاقن OMK Injector:** `نشط` / `محقون`
   - **موديول Vector / Portable Keystore:** `مفعّل`
   - **درع حماية PIF / TrickyStore:** `محمي`
4. ابحث عن التطبيق في **إدارة تطبيقات OMK و Vector** وشغّل مفتاح **OMK** بجانبه.
   - سيضيف VD-KeyVault التطبيق إلى `/data/misc/keystore/omk/injector.toml` مع **Hot-Reload** فوري بدون حقن داخل التطبيق.
   - مفتاح **Vector (إزالة StrongBox)** مستقل (مطفأ افتراضياً)؛ فعّله فقط إذا كشف «فاحص المفاتيح» وجود مفاتيح `StrongBox` أو `LSKF-Bound`.

#### الخطوة 2: توليد مفاتيح محمولة (تسجيل دخول نظيف لمرة واحدة)
1. ادخل على **معلومات التطبيق (App Info)** ← **إيقاف إجباري (Force Stop)** ← **مسح البيانات (Clear Storage / Clear Data)**.
   *(إذا كان التطبيق مثبتاً للتو ولم تفتحه بعد، تجاوز مسح البيانات.)*
2. افتح التطبيق وسجّل دخولك بشكل طبيعي (OTP / كلمة مرور / بصمة) وتأكد أنه يعمل بنجاح.

#### الخطوة 3: التأكد عبر «فاحص المفاتيح» (Inspector)
1. من تبويب **النسخ الاحتياطي** أو **مفاتيح OMK** اضغط **فحص** (`Inspect`) بجانب التطبيق.
2. تحقق من ظهور الشارة الخضراء: **«جاهز للفرمتة وتغيير الروم»**:
   - **مفاتيح OMK:** أكبر من `0` وجميعها بحالة **قابل للنقل** (`Portable`) وليست `مقيد بالقفل`.
   - **مفاتيح الهاردوير (HW TEE):** يجب أن تكون `0`. *(إن كانت أكبر من `0` فهذا يعني وجود مفاتيح قديمة؛ كرر الخطوة 2.)*
   - **سكوب Vector:** `مفعّل`.
   - **معرّف SSAID:** ظاهر بشكل صحيح.

#### الخطوة 4: نسخ خزينة OMK الرئيسية + إنشاء نسخة التطبيق
1. في تبويب **مفاتيح OMK** اضغط **نسخ خزينة OMK الرئيسية** (`Backup OMK Master Vault`).
   - يحفظ هذا الإجراء مجلد `_omk_vault/` الذي يضم `config.toml` و `injector.toml` و `keybox.xml` و `keymint.dat` ومفاتيح النظام `omk_system_keys.sqlite` (بما فيها `boot_level_key`).
2. انتقل إلى تبويب **النسخ الاحتياطي**، حدّد تطبيقاتك، اضغط **نسخ المحدد**، وتأكد من تفعيل:
   - **وضع النسخة:** `نسخة جديدة (الاحتفاظ بالقديمة)` (يمكنك إضافة وسم مثل `قبل-تغيير-الروم`).
   - **الأجزاء:** `APK (مع Split APKs)` + `بيانات التطبيق (CE)` + `مفاتيح Keystore (OhMyKeymint)` + `حسابات AccountManager` + `معرّف SSAID` (+ البيانات الخارجية / DE إن احتاجها التطبيق).
   - **الضغط:** `Zstd (سريع)`.
3. اضغط **بدء مهمة النسخ الاحتياطي** وتابعها في تبويب **المهام والإعدادات** حتى تكتمل.

---

### 3. التعايش الآمن مع `PIF` و `TrickyStore` المدمجين في Evolution X

في رومات مثل **Evolution X** توجد أدوات مدمجة لـ **Play Integrity Fix (PIF)** و **TrickyStore** تعتمد على مرور خدمات Google عبر مسار التوثيق الطبيعي.

- **ممنوع** إضافة `com.google.android.gms` أو `com.google.android.gsf` أو `com.android.vending` إلى `OhMyKeymint` `scoop`!
- يحميك **VD-KeyVault** تلقائياً عبر **درع حماية GMS** الذي يمنع إضافتها بضغطة خاطئة (سواء من الواجهة أو من سطر الأوامر)، ويعرض تنبيهاً فورياً إذا أُضيفت يدوياً من خارج الأداة.
- هكذا تحتفظ بـ **Strong Integrity** كاملة، وفي نفس الوقت تصبح تطبيقاتك المختارة قابلة للنقل عبر الفرمتة والرومات!

---

### 4. سر نجاة الاستعادة بعد Format Data أو روم جديد (`boot_level_key`)

بعد عمل **Format Data** وتثبيت `OhMyKeymint` على الروم الجديد، يُنشئ الموديول ملف `config.toml` ببذرة جديدة ومفتاح نظام `boot_level_key` (`namespace=1017`) مشفّر بالبذرة الجديدة. إذا استرجعت `config.toml` القديم فوق `keymaster.db` الجديد بدون مزامنة `boot_level_key`، سيتعطل `OhMyKeymint` فوراً بخطأ `INVALID_KEY_BLOB`!

**VD-KeyVault يعالج ذلك تلقائياً 100%:**
- عند الاستعادة على جهاز مفرمت (`cross_format=true`)، يكتشف اختلاف `config.toml`، فيقوم تلقائياً بتأسيس قاعدة `keymaster.db` من نسخة مفاتيح النظام المتطابقة في `_omk_vault/omk_system_keys.sqlite`، ويصفّر `crash_count`، ويدمج مفاتيح كل تطبيق مستعاد بالـ `new_uid` الجديد، ثم يجهّز سكربت إقلاع مبكر ذاتي الحذف في `/data/adb/post-fs-data.d/99-vdkv-apply.sh` يعمل **قبل** تشغيل OhMyKeymint وخدمات النظام!

#### الترتيب الدقيق للاستعادة بعد Format Data / تغيير الروم:
1. **قبل الفرمتة:** انسخ مجلد النسخ الاحتياطي كاملاً (مثل `/sdcard/Download/VDKeyVault` شاملاً `_omk_vault/`) إلى الكمبيوتر أو فلاش USB.
2. **بعد الفرمتة وتثبيت الروم الجديد:** أكمل الإعداد الأولي وضَع رمز قفل الشاشة.
3. **ثبّت الموديولات الأساسية بالترتيب:**
   - **KernelSU / KernelSU Next / APatch**
   - موديول **Vector (LSPosed)**
   - موديول **OhMyKeymint v1.3.0+**
   - موديول **VD-KeyVault v1.0.1**
   - أعد تشغيل الجوال مرة واحدة.
4. **ثبّت موديول Portable Keystore المرفق** وفعّله في Vector Manager:
   ```sh
   pm install -r /data/adb/modules/vd_keyvault/extras/PortableKeystore.apk
   ```
5. **انسخ مجلد النسخ الاحتياطي** إلى الجوال (مثلاً `/sdcard/Download/VDKeyVault`).
6. افتح **VD-KeyVault WebUI** ← **الاستعادة والمجلدات** ← **استعراض المجلدات** واختر مجلد النسخ واضغط **اعتماد هذا المجلد**.
7. استعد تطبيقاتك (يمكنك استعادة عدة تطبيقات متتالية قبل إعادة التشغيل؛ VD-KeyVault يجمعها كلها في نفس الجلسة المجدولة!).
8. اضغط على شريط التنبيه **إعادة التشغيل الآن** (`Reboot Now`).
9. بعد الإقلاع، افتح تطبيقاتك — ستجدها مسجّلة الدخول وكأن الفرمتة لم تحدث!

---

### 5. التوافق مع نسخ Neo Backup (`Hf`)

- افتح **الاستعادة والمجلدات** ← **استعراض المجلدات** ← اختر `/sdcard/Download/Hf` (موجود مسبقاً في المفضلة).
- يتعرّف VD-KeyVault تلقائياً على نسخ **Neo Backup v8** (`*.properties` + `base.apk` + `split_*.apk` + `data.tar.zst` + `device_protected_files.tar.zst` + `external_files.tar.zst`) ويتيح استعادتها مباشرة.
- **ملاحظة:** نسخ Neo Backup القديمة لا تحتوي على مفاتيح `OhMyKeymint` أو `AccountManager`. بعد استعادتها، أضف التطبيق إلى `OhMyKeymint` وخذ نسخة جديدة بواسطة VD-KeyVault للمستقبل.

---

<a id="troubleshooting"></a>
## Part 3: Troubleshooting / حل المشاكل الشائعة

| Symptom / الأعراض | Root Cause / السبب الجذري | Exact Fix / الحل الدقيق |
|---|---|---|
| **`AEADBadTagException` or `ErrorCode(-30)` after restore** | App keys were created in Hardware TEE or with `LSKF` SuperEncryption before adding to OMK + Vector, or `config.toml` wasn't restored. | Verify `OMK Keys → Inspector` shows `Portable` (not `LSKF-Bound`) and `HW TEE Keys = 0`. Clear data once while in OMK + Vector, re-login, then take a new backup. |
| **OhMyKeymint stopped / `INVALID_KEY_BLOB` / `crash_count > 0`** | Live `keymaster.db` `boot_level_key` (`namespace=1017`) mismatched restored `config.toml` seed. | Run **OMK Keys → Restore OMK Master Vault** (which seeds `omk_system_keys.sqlite` and clears `crash_count`), then reboot. |
| **App opens cleanly but asks to log in again (no Keystore crash)** | App stores session token in `AccountManager` (`accounts_ce/de.db`) or binds token to `SSAID`. | Ensure **AccountManager** and **SSAID** checkboxes were enabled on BOTH Backup and Restore, then reboot after restore. |
| **Play Integrity / Wallet broke after tweaking OMK** | `com.google.android.gms`, `com.google.android.gsf`, or `com.android.vending` was manually added to `injector.toml`. | Remove all Google packages in **OMK Keys** (shield must show **Protected**) and tap **Hot-Reload OMK** (or reboot). |
| **Check post-fs-data apply result after reboot** | Need to confirm atomic early-boot swap succeeded. | Inspect `/data/local/tmp/vdkv_apply.log`. Automatic pre-apply backups are kept in `/data/local/tmp/vdkv_rollback_*`. |
| **Split APK restore fails on Android 17** | Third-party tools using legacy `pm install-multiple`. | Always restore via VD-KeyVault (uses staged `pm install-create -r -S` / `install-write` / `install-commit`). |
