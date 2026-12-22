/**
 * 📥 مزامنة ملفات الدرايف → Supabase (مباشرة، من غير جهاز الشركة ولا n8n)
 * TOUCH EL ZENOUKI — المناديب الخارجيين
 *
 * بيراقب فولدر الدرايف كل دقيقة: أي ملف إكسيل يتغيّر (النقدي، السيلز، الشيكات، اليومية، الأرصدة، المخزون)
 * بيتقري ويتكتب في Supabase بنفس طريقة فلو «تحديث البيانات» القديم بالظبط.
 *
 * التركيب (مرة واحدة):
 *   1) script.google.com ← مشروع جديد ← الصق الملف ده كله مكان الكود
 *   2) اختار الدالة  setup  من فوق واضغط ▶ تشغيل، ووافق على الصلاحيات
 *   3) setup بيعمل تجربة من غير ما يكتب حاجة؛ بعد المراجعة بيتفتح من ناحية Supabase ويشتغل لوحده كل دقيقة.
 *
 * دوال مفيدة:
 *   syncNow()        — شيّك دلوقتي (نفس اللي بيحصل كل دقيقة)
 *   syncLatestAll()  — اقرا آخر نسخة من كل نوع ملف دلوقتي حتى لو ما اتغيّرتش
 *   status()         — اعرض آخر تحديث لكل ملف
 */

const CFG = {
  FOLDER_ID: '193P6oDKQtyhulayKN9jCH-eqT5CiICO8',
  SB_URL: 'https://zdwiiymjgacxylgdrtsm.supabase.co',
  SB_KEY: 'sb_publishable_WsFj6BKtcV5JP3YTWH9r5g_1TdS791b', // مفتاح عام (نفس اللي في التطبيق)
  CHUNK: 2000
};

// اسم الملف (بعد التطبيع) ← نوعه وطريقة قراءته — نفس إعدادات n8n
const ROUTES = [
  { match: 'نقدي',          kind: 'cash',        read: { headerRow: true },                               parse: parseCash_ },
  { match: 'sales',         kind: 'invoices',    read: { headerRow: true, range: 'A7:Z100000' },          parse: parseInvoices_ },
  { match: 'شيكات المحصله', kind: 'cheque_coll', read: { headerRow: true },                               parse: parseChequeColl_ },
  { match: 'تحليلي',        kind: 'cheques',     read: { headerRow: false, range: 'A7:Z1000', asString: true }, parse: parseCheques_ },
  { match: 'يوميه',         kind: 'journal',     read: { headerRow: true },                               parse: parseJournal_ },
  { match: 'ارصده',         kind: 'balances',    read: { headerRow: true, range: 'A16:AZ1000' },          parse: parseBalances_ },
  { match: 'المخزون',       kind: 'stock',       read: { headerRow: true },                               parse: parseStock_ }
];
const REPLACE_KINDS = { cheques: 1, balances: 1, stock: 1 };

const normName_ = s => String(s || '').toLowerCase().replace(/[أإآ]/g, 'ا').replace(/ة/g, 'ه').replace(/ى/g, 'ي').replace(/\s+/g, ' ');
const routeOf_ = name => (String(name).indexOf('~$') === 0 ? null : ROUTES.find(r => normName_(name).indexOf(r.match) > -1) || null);

// ================= التركيب =================
function setup() {
  const props = PropertiesService.getScriptProperties();
  let key = props.getProperty('INGEST_KEY');
  if (!key) {
    key = (Utilities.getUuid() + Utilities.getUuid() + Utilities.getUuid()).replace(/-/g, '');
    props.setProperty('INGEST_KEY', key);
  }
  const reg = rpc_('erp_register', { p_key: key });
  if (!reg.ok) throw new Error('❌ التسجيل في Supabase فشل: ' + (reg.error || JSON.stringify(reg)) + ' — كلّم Claude');

  // نعلّم الملفات الموجودة دلوقتي إنها «اتقرت» عشان ما نرجّعش نسخ قديمة فوق الجديدة
  const seen = {};
  listFiles_().forEach(f => { seen[f.id] = f.modified; });
  props.setProperty('SEEN', JSON.stringify(seen));

  ScriptApp.getProjectTriggers().forEach(t => { if (t.getHandlerFunction() === 'syncNow') ScriptApp.deleteTrigger(t); });
  ScriptApp.newTrigger('syncNow').timeBased().everyMinutes(1).create();
  Logger.log('✅ تمام — المزامنة متركّبة. ملفات في الفولدر: ' + Object.keys(seen).length);
  dryRun();
}

// 🧪 تجربة من غير كتابة: بيقرا آخر ملف من كل نوع ويقارن المفاتيح باللي في Supabase
function dryRun() {
  const key = PropertiesService.getScriptProperties().getProperty('INGEST_KEY');
  const latest = {};
  listFiles_().filter(f => f.route).forEach(f => { if (!latest[f.route.kind] || f.modified > latest[f.route.kind].modified) latest[f.route.kind] = f; });
  Object.keys(latest).forEach(kind => {
    const f = latest[kind];
    let info;
    try {
      const rows = f.route.parse(readSheet_(f, f.route.read));
      const keys = rows.map(r => kind === 'balances' ? r['حساب العميل'] : kind === 'stock' ? r['رقم الصنف'] : r.unique_key);
      let existing = 0, tableRows = null;
      for (let i = 0; i < keys.length; i += 5000) {
        const c = rpc_('erp_check', { p_key: key, p_kind: kind, p_keys: keys.slice(i, i + 5000) });
        if (!c.ok) throw new Error(c.error);
        existing += c.existing; tableRows = c.table_rows;
      }
      info = { rows: rows.length, existing: existing, table_rows: tableRows, sample: rows.slice(0, 2) };
      rpc_('erp_log', { p_key: key, p_kind: 'test_' + kind, p_file: f.name, p_modified: f.modified, p_rows: rows.length, p_status: 'ok', p_msg: JSON.stringify(info) });
    } catch (e) {
      info = { error: String(e && e.message || e) };
      rpc_('erp_log', { p_key: key, p_kind: 'test_' + kind, p_file: f.name, p_modified: f.modified, p_rows: 0, p_status: 'error', p_msg: info.error });
    }
    Logger.log('🧪 ' + kind + ' (' + f.name + '): ' + JSON.stringify(info).slice(0, 300));
  });
}

// ================= كل دقيقة =================
function syncNow() { runSync_(false); }
function syncLatestAll() { runSync_(true); }

function runSync_(forceLatest) {
  const lock = LockService.getScriptLock();
  if (!lock.tryLock(5000)) return;
  try {
    const props = PropertiesService.getScriptProperties();
    const key = props.getProperty('INGEST_KEY');
    if (!key) throw new Error('شغّل setup الأول');
    const sw = rpc_('erp_enabled', { p_key: key });
    if (!sw.enabled) return;              // لسه مقفول من ناحية Supabase (فترة التجربة)
    const seen = JSON.parse(props.getProperty('SEEN') || '{}');

    let files = listFiles_().filter(f => f.route);
    if (forceLatest) {
      const latest = {};
      files.forEach(f => { if (!latest[f.route.kind] || f.modified > latest[f.route.kind].modified) latest[f.route.kind] = f; });
      files = Object.keys(latest).map(k => latest[k]);
    } else {
      files = files.filter(f => seen[f.id] !== f.modified);
    }
    files.sort((a, b) => a.modified < b.modified ? -1 : 1);   // الأقدم الأول → الأحدث يكسب

    const started = Date.now();
    for (const f of files) {
      if (Date.now() - started > 4.5 * 60 * 1000) break;      // نسيب الباقي للدقيقة الجاية
      let n = 0;
      try {
        n = processFile_(f, key);
        rpc_('erp_log', { p_key: key, p_kind: f.route.kind, p_file: f.name, p_modified: f.modified, p_rows: n, p_status: 'ok', p_msg: null });
      } catch (e) {
        rpc_('erp_log', { p_key: key, p_kind: f.route.kind, p_file: f.name, p_modified: f.modified, p_rows: n, p_status: 'error', p_msg: String(e && e.message || e) });
        Logger.log('❌ ' + f.name + ': ' + (e && e.message || e));
      }
      seen[f.id] = f.modified;            // حتى لو فشل: ما نعيدش نفس النسخة كل دقيقة (هيتقري تاني لما الملف يتعدّل)
      props.setProperty('SEEN', JSON.stringify(seen));
    }
  } finally {
    lock.releaseLock();
  }
}

function listFiles_() {
  const out = [];
  const it = DriveApp.getFolderById(CFG.FOLDER_ID).getFiles();
  while (it.hasNext()) {
    const f = it.next();
    out.push({ id: f.getId(), name: f.getName(), mime: f.getMimeType(), modified: f.getLastUpdated().toISOString(), route: routeOf_(f.getName()) });
  }
  return out;
}

function processFile_(f, key) {
  const items = readSheet_(f, f.route.read);
  const rows = f.route.parse(items);
  if (REPLACE_KINDS[f.route.kind]) {
    const r = rpc_('erp_ingest', { p_key: key, p_kind: f.route.kind, p_rows: rows });
    if (!r.ok) throw new Error(r.error || JSON.stringify(r));
  } else {
    for (let i = 0; i < rows.length; i += CFG.CHUNK) {
      const r = rpc_('erp_ingest', { p_key: key, p_kind: f.route.kind, p_rows: rows.slice(i, i + CFG.CHUNK) });
      if (!r.ok) throw new Error(r.error || JSON.stringify(r));
    }
  }
  Logger.log('✅ ' + f.name + ' → ' + f.route.kind + ': ' + rows.length + ' صف');
  return rows.length;
}

// ================= قراءة الإكسيل (زي SheetJS في n8n بالظبط) =================
function readSheet_(f, opt) {
  let ssId = f.id, tmp = null;
  if (f.mime !== MimeType.GOOGLE_SHEETS) {
    // نحوّله لشيت مؤقت عشان نقدر نقراه، وبعدين نمسحه
    const res = UrlFetchApp.fetch('https://www.googleapis.com/drive/v3/files/' + f.id + '/copy?supportsAllDrives=true', {
      method: 'post', contentType: 'application/json', muteHttpExceptions: true,
      headers: { Authorization: 'Bearer ' + ScriptApp.getOAuthToken() },
      payload: JSON.stringify({ name: '__tmp_sync_' + f.name, mimeType: 'application/vnd.google-apps.spreadsheet' })
    });
    if (res.getResponseCode() !== 200) throw new Error('تحويل الملف فشل: ' + res.getContentText().slice(0, 300));
    tmp = JSON.parse(res.getContentText()).id;
    ssId = tmp;
  }
  try {
    const ss = SpreadsheetApp.openById(ssId);
    const tz = ss.getSpreadsheetTimeZone();
    const sh = ss.getSheets()[0];
    const rng = sh.getDataRange();
    const vals = rng.getValues();
    const disp = opt.asString ? rng.getDisplayValues() : null;

    // الخلية → قيمة: التاريخ دايمًا yyyy-mm-dd، والفاضي = undefined (زي SheetJS)
    const cell = (r, c) => {
      const v = vals[r][c];
      if (v instanceof Date) return isNaN(v) ? undefined : Utilities.formatDate(v, tz, 'yyyy-MM-dd');
      if (v === '' || v === null) return undefined;
      return opt.asString ? disp[r][c] : v;
    };

    let r0 = 0, c0 = 0, r1 = vals.length - 1, c1 = (vals[0] || []).length - 1;
    if (opt.range) {
      const m = opt.range.match(/^([A-Z]+)(\d+):([A-Z]+)(\d+)$/);
      c0 = colIdx_(m[1]); r0 = +m[2] - 1; c1 = Math.min(c1, colIdx_(m[3])); r1 = Math.min(r1, +m[4] - 1);
    }

    if (opt.headerRow === false) {          // صفوف كـ Arrays
      const out = [];
      for (let r = r0; r <= r1; r++) {
        const row = [];
        for (let c = c0; c <= c1; c++) row.push(cell(r, c));
        out.push(row);
      }
      return out;
    }

    // أول صف = العناوين — نفس تسمية SheetJS: الفاضي __EMPTY ثم __EMPTY_1 ...، والمكرر name_1
    if (r0 > r1) return [];
    const hdr = [], cnt = {};
    for (let c = c0; c <= c1; c++) {
      let v = cell(r0, c);
      v = v === undefined ? '__EMPTY' : String(v);
      let vv = v, k = cnt[v] || 0;
      if (!k) cnt[v] = 1;
      else { do { vv = v + '_' + (k++); } while (cnt[vv]); cnt[v] = k; cnt[vv] = 1; }
      hdr.push(vv);
    }
    const out = [];
    for (let r = r0 + 1; r <= r1; r++) {
      const o = {}; let any = false;
      for (let c = c0; c <= c1; c++) {
        const v = cell(r, c);
        if (v !== undefined) { o[hdr[c - c0]] = v; any = true; }
      }
      if (any) out.push(o);
    }
    return out;
  } finally {
    if (tmp) {
      const del = UrlFetchApp.fetch('https://www.googleapis.com/drive/v3/files/' + tmp + '?supportsAllDrives=true', {
        method: 'delete', muteHttpExceptions: true, headers: { Authorization: 'Bearer ' + ScriptApp.getOAuthToken() }
      });
      // لو المسح ما نفعش نرميه في سلة المهملات (وده كمان بيخلي جوجل يدّي صلاحية الدرايف الكاملة اللي التحويل محتاجها)
      if (del.getResponseCode() >= 300) { try { DriveApp.getFileById(tmp).setTrashed(true); } catch (e) {} }
    }
  }
}
const colIdx_ = s => s.split('').reduce((a, ch) => a * 26 + ch.charCodeAt(0) - 64, 0) - 1;

// ================= Supabase =================
function rpc_(fn, body) {
  const res = UrlFetchApp.fetch(CFG.SB_URL + '/rest/v1/rpc/' + fn, {
    method: 'post', contentType: 'application/json', muteHttpExceptions: true,
    headers: { apikey: CFG.SB_KEY, Authorization: 'Bearer ' + CFG.SB_KEY },
    payload: JSON.stringify(body)
  });
  const txt = res.getContentText();
  if (res.getResponseCode() >= 300) return { ok: false, error: 'HTTP ' + res.getResponseCode() + ': ' + txt.slice(0, 500) };
  try { return JSON.parse(txt); } catch (e) { return { ok: false, error: txt.slice(0, 500) }; }
}

function status() {
  const s = rpc_('field_sync_status', {});
  Object.keys(s).forEach(k => Logger.log(k + ': ' + JSON.stringify(s[k])));
}

// ================= أدوات مشتركة (من n8n) =================
const pad_ = n => String(n).padStart(2, '0');
const has_ = v => v !== undefined && v !== null && String(v).trim() !== '';
const numOrNull_ = v => {
  if (v === null || v === undefined || v === '') return null;
  const n = typeof v === 'number' ? v : Number(String(v).replace(/[,،\s\u200e\u200f]/g, ''));
  return isFinite(n) ? n : null;
};
const txt_ = v => (v === null || v === undefined || v === '') ? null : String(v);
// تاريخ بصيغة M/D (افتراضي Excel) — نفس toISO في فلوهات السيلز/اليومية/الشيكات المحصلة
const toISO_MD_ = v => {
  if (v === null || v === undefined || v === '') return null;
  if (v instanceof Date && !isNaN(v)) return v.getFullYear() + '-' + pad_(v.getMonth() + 1) + '-' + pad_(v.getDate());
  const s = String(v).replace(/[\u200e\u200f]/g, '').trim();
  if (!s) return null;
  if (/^\d{4}-\d{2}-\d{2}/.test(s)) return s.slice(0, 10);
  if (/^\d{4,6}(\.\d+)?$/.test(s)) {
    const d = new Date((Math.floor(parseFloat(s)) - 25569) * 86400000);
    return isNaN(d) ? null : d.toISOString().slice(0, 10);
  }
  const p = s.split(/[\/\-.\s]/).filter(Boolean);
  if (p.length >= 3 && p.slice(0, 3).every(x => /^\d+$/.test(x))) {
    const a = p[0], b = p[1], c = p[2];
    const yr = c.length === 2 ? '20' + c : c;
    let month = a, day = b;
    if (+a > 12) { day = a; month = b; }
    const iso = yr + '-' + pad_(month) + '-' + pad_(day);
    return isNaN(new Date(iso)) ? null : iso;
  }
  return null;
};
const toArray_ = (obj) => {
  if (Array.isArray(obj)) return obj;
  if (obj && Array.isArray(obj.row)) return obj.row;
  const keys = Object.keys(obj || {});
  if (keys.length === 1 && Array.isArray(obj[keys[0]])) return obj[keys[0]];
  const rowKeys = keys.filter(k => /^row_\d+$/.test(k));
  if (rowKeys.length) {
    const max = Math.max.apply(null, rowKeys.map(k => +k.slice(4)));
    const arr = [];
    for (let i = 0; i <= max; i++) arr.push(obj['row_' + i]);
    return arr;
  }
  const arr = [];
  keys.forEach((k, i) => { const m = k.match(/^__EMPTY_(\d+)$/); arr[m ? +m[1] : i] = obj[k]; });
  return arr;
};

// ================= 1) النقدي → cash_collections =================
function parseCash_(items) {
  const rawRows = items.map(toArray_);
  const clean = v => (v instanceof Date ? v.toISOString() : String(v === null || v === undefined ? '' : v)).replace(/[\u200e\u200f\u202a-\u202e]/g, '').trim();
  const num = v => Number(String(v === null || v === undefined ? '' : v).replace(/[,،\s]/g, '')) || 0;
  const toISO = (v) => {
    if (v == null || v === '') return '';
    if (v instanceof Date && !isNaN(v)) return v.getFullYear() + '-' + pad_(v.getMonth() + 1) + '-' + pad_(v.getDate());
    const s = clean(v);
    if (!s) return '';
    if (/^\d{4}-\d{2}-\d{2}/.test(s)) return s.slice(0, 10);
    if (/^\d{5}(\.\d+)?$/.test(s)) { const d = new Date((Math.floor(parseFloat(s)) - 25569) * 86400 * 1000); return isNaN(d) ? '' : d.toISOString().slice(0, 10); }
    const p = s.split(/[\/\-.]/);
    if (p.length === 3 && /^\d+$/.test(p[0])) {
      const a = p[0].trim(), b = p[1].trim(), c = p[2].trim();
      const yr = c.length === 2 ? '20' + c : c;
      let day, month;
      if (+b > 12) { month = a; day = b; } else { day = a; month = b; }
      const iso = yr + '-' + pad_(month) + '-' + pad_(day);
      return isNaN(new Date(iso)) ? '' : iso;
    }
    const d = new Date(s);
    return isNaN(d) ? '' : d.getFullYear() + '-' + pad_(d.getMonth() + 1) + '-' + pad_(d.getDate());
  };

  let codeIdx = -1, nameIdx = -1, expectCode = false, creditIdx = -1, debitIdx = -1, dateIdx = -1, textIdx = -1, receiptIdx = -1;
  let curCode = '', curName = '';
  const out = [], seen = {};
  let noDate = 0;

  for (const rowRaw of rawRows) {
    const row = (rowRaw || []).map(clean);
    if (!row.some(Boolean)) continue;
    const hc = row.indexOf('حساب العميل');
    if (hc > -1) { codeIdx = hc; nameIdx = row.indexOf('الاسم'); expectCode = true; continue; }
    if (expectCode) {
      if (codeIdx > -1 && /^\d+$/.test(row[codeIdx] || '')) {
        curCode = row[codeIdx];
        curName = nameIdx > -1 ? (row[nameIdx] || '') : '';
        if (!curName) curName = row.filter(v => /[ء-ي]/.test(v)).sort((a, b) => b.length - a.length)[0] || '';
        expectCode = false;
      }
      continue;
    }
    if (row.indexOf('التاريخ') > -1) { dateIdx = row.indexOf('التاريخ'); textIdx = row.indexOf('النص'); receiptIdx = row.indexOf('الإيصال'); continue; }
    if (row.indexOf('دائن') > -1) { creditIdx = row.indexOf('دائن'); debitIdx = row.indexOf('مدين'); continue; }
    if (row.some(c => /حساب العميل\s*:/.test(c))) continue;

    const rIdx = receiptIdx > -1 && /^Cash-in/i.test(row[receiptIdx] || '') ? receiptIdx : row.findIndex(c => /^Cash-in/i.test(c));
    if (rIdx === -1 || !curCode) continue;
    const receipt = row[rIdx];

    let credit = creditIdx > -1 ? num(row[creditIdx]) : 0;
    const debit = debitIdx > -1 ? num(row[debitIdx]) : 0;
    if (!credit) {
      for (let i = 0; i < row.length; i++) {
        const c = row[i];
        if (i === rIdx || i === dateIdx || !c || c === 'EGP' || /[ء-ي]/.test(c)) continue;
        const n = num(c);
        if (Math.abs(n) > Math.abs(credit)) credit = n;
      }
    }

    let rawDate = dateIdx > -1 ? (rowRaw[dateIdx] === undefined || rowRaw[dateIdx] === null ? '' : rowRaw[dateIdx]) : '';
    let iso = toISO(rawDate);
    if (!iso) {
      for (let i = 0; i < (rowRaw || []).length; i++) {
        if (i === rIdx) continue;
        const v = rowRaw[i], s = clean(v);
        if (!(v instanceof Date) && !/^\d{1,2}[\/\-.]\d{1,2}[\/\-.]\d{2,4}$/.test(s) && !/^\d{4}-\d{2}-\d{2}/.test(s)) continue;
        const t = toISO(v);
        if (t) { iso = t; rawDate = v; break; }
      }
    }
    if (!iso) noDate++;

    const txt = textIdx > -1 ? (row[textIdx] || '') : '';
    const dupKey = curCode + '|' + receipt + '|' + iso + '|' + credit + '|' + debit + '|' + txt;
    if (seen[dupKey]) continue;
    seen[dupKey] = 1;
    out.push({
      'كود العميل': curCode, 'اسم العميل': curName, 'مبلغ العملة': credit, 'مدين': debit,
      'النص': txt || (row.find(c => /دفع/.test(c)) || ''), 'تاريخ التحصيل': iso || null, 'التاريخ الأصلي': clean(rawDate),
      'رقم الإيصال': receipt, 'نوع الدفع': 'نقدي', 'unique_key': dupKey
    });
  }
  if (!out.length) throw new Error('❌ مفيش أي حركة Cash-in — صفوف: ' + rawRows.length);
  if (noDate === out.length) throw new Error('⚠️ الحركات اتقرت بس التواريخ فاضية | dateIdx=' + dateIdx);
  return out;
}

// ================= 2) السيلز → invoices =================
function parseInvoices_(items) {
  const out = [];
  for (const r of items) {
    if (!has_(r['رقم أمر البيع']) || !has_(r['الكمية']) || !has_(r['اسم الصنف']) || !has_(r['المبلغ بالعملة الافتراضية'])) continue;
    out.push({
      'الفاتورة': txt_(r['الفاتورة']), 'رقم البيع': txt_(r['رقم أمر البيع']), 'التاريخ': toISO_MD_(r['التاريخ']),
      'رقم الصنف': txt_(r['رقم الصنف']), 'اسم الصنف': txt_(r['اسم الصنف']), 'مجموعة الصنف': txt_(r['مجموعة الصنف']),
      'الكمية': numOrNull_(r['الكمية']), 'سعر الوحدة': numOrNull_(r['سعر الوحدة']),
      'الخصم فى البلد بالعملة الافتراضية': numOrNull_(r['الخصم فى البلد بالعملة الافتراضية']),
      'المبلغ بالعملة الافتراضية': numOrNull_(r['المبلغ بالعملة الافتراضية']),
      'مجموعة العملاء': txt_(r['مجموعة العملاء']), 'شريحة': txt_(r['شريحة']), 'حساب الفواتير': txt_(r['حساب الفواتير']),
      'الأسم': txt_(r['الأسم']), 'رقم الحساب': txt_(r['رقم الحساب']),
      // نفس صيغة المفتاح القديمة بالظبط
      'unique_key': String(r['الفاتورة'] || '') + '|' + String(r['رقم أمر البيع'] || '') + '|' + String(r['رقم الصنف'] || '')
    });
  }
  return out;
}

// ================= 3) الشيكات المحصلة → cheque_collections =================
function parseChequeColl_(items) {
  const seen = {}, out = [];
  for (const j of items) {
    const acct = String(j['__EMPTY'] === undefined || j['__EMPTY'] === null ? '' : j['__EMPTY']).trim();
    const amount = j['__EMPTY_4'];
    const chequeNo = String(j['__EMPTY_5'] === undefined || j['__EMPTY_5'] === null ? '' : j['__EMPTY_5']).trim();
    if (!/^\d+$/.test(acct)) continue;
    if (amount === undefined || amount === null || amount === '') continue;
    if (!chequeNo) continue;
    const ukey = acct + '|' + chequeNo + '|' + String(amount);
    if (seen[ukey]) continue;
    seen[ukey] = 1;
    out.push({
      'حساب العميل': acct, 'الأسم': txt_(j['__EMPTY_2']), 'مبلغ العملة': numOrNull_(amount), 'رقم الشيك': chequeNo,
      'تاريخ الأستحقاق': toISO_MD_(j['__EMPTY_7']), 'تاريخ التحصيل': toISO_MD_(j['__EMPTY_8']), 'شريحة': txt_(j['__EMPTY_11']),
      'unique_key': ukey
    });
  }
  return out;
}

// ================= 4) تحليلي الشيكات → cheques (استبدال كامل) =================
function parseCheques_(items) {
  const I_CHEQUE = 0, I_NAME = 3, I_STATUS = 4, I_LOC = 5, I_CUR = 7, I_AMOUNT = 8, I_RECV = 9, I_DUE = 10, I_MOVE = 11, I_LAST = 14;
  const STATUS_RANK = { customerchegreceive: 1, customercheqreceive: 1, undercollection: 2, settled: 3, honoured: 3, cleared: 3, dishonoured: 4, rejected: 4 };
  const clean = v => (v instanceof Date ? v.toISOString() : String(v === null || v === undefined ? '' : v)).replace(/[\u200e\u200f\u202a-\u202e]/g, '').trim();
  const num = v => { const n = Number(String(v === null || v === undefined ? '' : v).replace(/[,،\s]/g, '')); return isNaN(n) ? 0 : n; };
  const toISO = (v) => {
    if (v === null || v === undefined || v === '') return '';
    if (v instanceof Date && !isNaN(v)) return v.getFullYear() + '-' + pad_(v.getMonth() + 1) + '-' + pad_(v.getDate());
    const s = clean(v);
    if (!s) return '';
    if (/^\d{4}-\d{2}-\d{2}/.test(s)) return s.slice(0, 10);
    if (/^\d{5}(\.\d+)?$/.test(s)) { const d = new Date((Math.floor(parseFloat(s)) - 25569) * 86400 * 1000); return isNaN(d) ? '' : d.toISOString().slice(0, 10); }
    const p = s.split(/[\/\-.]/);
    if (p.length === 3 && /^\d+$/.test(p[0])) {
      const a = p[0].trim(), b = p[1].trim(), c = p[2].trim();
      const yr = c.length === 2 ? '20' + c : c;
      let month = a, day = b;
      if (Number(a) > 12) { month = b; day = a; }
      const iso = yr + '-' + pad_(month) + '-' + pad_(day);
      return isNaN(new Date(iso)) ? '' : iso;
    }
    const d = new Date(s);
    return isNaN(d) ? '' : d.getFullYear() + '-' + pad_(d.getMonth() + 1) + '-' + pad_(d.getDate());
  };
  const rank = s => STATUS_RANK[String(s || '').toLowerCase().replace(/\s/g, '')] || 0;

  const rawRows = items.map(toArray_);
  const map = {};
  let curCode = '', curName = '';
  for (const rowRaw of rawRows) {
    const row = (rowRaw || []).map(clean);
    if (!row.some(Boolean)) continue;
    let isHeader = false;
    for (const cell of row) {
      const mCode = cell.match(/رقم\s*العميل\s*:\s*(\d+)/);
      if (mCode) { curCode = mCode[1]; isHeader = true; }
      const mName = cell.match(/الأسم\s*:\s*(.+)$/) || cell.match(/الاسم\s*:\s*(.+)$/);
      if (mName) { curName = mName[1].trim(); isHeader = true; }
    }
    if (isHeader) continue;
    if (row.some(c => /المجموع/.test(c))) { curCode = ''; curName = ''; continue; }

    const cheque = row[I_CHEQUE] || '', amount = num(row[I_AMOUNT]), status = row[I_STATUS] || '';
    if (!cheque || !amount || !status) continue;
    if (/تعريف|الشيك\s*الخارج/.test(cheque)) continue;

    const name = row[I_NAME] || curName || '';
    const moveISO = toISO(rowRaw[I_MOVE]), dueISO = toISO(rowRaw[I_DUE]), lastUpd = row[I_LAST] || '';
    const key = (curCode || '') + '|' + cheque + '|' + amount;
    const cand = { code: curCode, name, cheque, amount, status, lastUpdate: lastUpd, location: row[I_LOC] || '', currency: row[I_CUR] || '', received: row[I_RECV] || '', dueISO, moveISO, moves: 1 };
    const prev = map[key];
    if (!prev) { map[key] = cand; continue; }
    prev.moves++;
    let better = false;
    if (moveISO && prev.moveISO) better = moveISO > prev.moveISO;
    else if (moveISO && !prev.moveISO) better = true;
    if (!better && rank(status) > rank(prev.status)) better = true;
    if (!better && lastUpd && String(status).toLowerCase() === String(lastUpd).toLowerCase() && String(prev.status).toLowerCase() !== String(lastUpd).toLowerCase()) better = true;
    if (better) {
      const moves = prev.moves;
      map[key] = cand; map[key].moves = moves;
      if (!map[key].dueISO) map[key].dueISO = prev.dueISO;
      if (!map[key].code) map[key].code = prev.code;
    } else {
      if (!prev.dueISO && dueISO) prev.dueISO = dueISO;
      if (!prev.code && curCode) prev.code = curCode;
    }
  }
  const today = new Date(); today.setHours(0, 0, 0, 0);
  return Object.keys(map).map(k => {
    const c = map[k];
    let daysToDue = null;
    if (c.dueISO) { const d = new Date(c.dueISO); if (!isNaN(d)) daysToDue = Math.round((d - today) / 864e5); }
    return {
      'كود العميل': txt_(c.code), 'الأسم': txt_(c.name), 'تعريف الشيك الخارجى': txt_(c.cheque), 'مبلغ العملة': c.amount,
      'الحالة': txt_(c.lastUpdate || c.status), 'تاريخ الاستحقاق': c.dueISO || null,
      'أيام للاستحقاق': daysToDue === null ? null : String(daysToDue), 'تاريخ آخر حركة': c.moveISO || null,
      'تم استلامه': txt_(c.received), 'الموقع': txt_(c.location), 'العملة': txt_(c.currency), 'عدد الحركات': c.moves,
      'unique_key': c.code + '|' + c.cheque + '|' + c.amount
    };
  });
}

// ================= 5) يومية المبيعات → sales_journal =================
function parseJournal_(items) {
  const byKey = {};
  for (const j of items) {
    const invoice = j['الفاتورة'];
    if (invoice === undefined || invoice === null || String(invoice).trim() === '') continue;
    byKey[String(j['الفاتورة'] || '') + '|' + String(j['أمر المبيعات'] || '')] = j;   // آخر صف يكسب
  }
  return Object.keys(byKey).map(ukey => {
    const r = byKey[ukey];
    return {
      'الفاتورة': txt_(r['الفاتورة']), 'حساب الفاتورة': txt_(r['حساب الفاتورة']), 'الاسم': txt_(r['الاسم']),
      'أمر المبيعات': txt_(r['أمر المبيعات']), 'التاريخ': toISO_MD_(r['التاريخ']), 'الإيصال': txt_(r['الإيصال']),
      'مبلغ الفاتورة': numOrNull_(r['مبلغ الفاتورة']), 'مجموعة العملاء': txt_(r['مجموعة العملاء']),
      'مجموعة العمولات': txt_(r['مجموعة العمولات']), 'unique_key': ukey
    };
  });
}

// ================= 6) الأرصدة → customer_balances (استبدال كامل) =================
function parseBalances_(items) {
  const byCode = {};
  for (const j of items) {
    const code = String(j['حساب العميل'] === undefined || j['حساب العميل'] === null ? '' : j['حساب العميل']).replace(/[\u200e\u200f]/g, '').trim();
    if (!code || /مجموع|اجمالي|إجمالي|حساب العميل/.test(code)) continue;
    byCode[code] = j;
  }
  const codes = Object.keys(byCode);
  if (!codes.length) throw new Error('❌ ملف الأرصدة مفيهوش أي عميل — الجدول ما اتمسحش');
  return codes.map(code => {
    const r = byCode[code];
    return { 'حساب العميل': code, 'الاسم': txt_(r['الاسم']), 'الرصيد الافتتاحي': numOrNull_(r['الرصيد الافتتاحي']), 'مدين': numOrNull_(r['مدين']), 'رصيد الإقفال': numOrNull_(r['رصيد الإقفال']) };
  });
}

// ================= 7) المخزون → stock (استبدال كامل) =================
function parseStock_(items) {
  const out = [];
  for (const j of items) {
    const code = j['رقم الصنف'];
    if (code === undefined || code === null || String(code).trim() === '') continue;
    if (/مجموع|اجمالي|إجمالي/.test(String(code))) continue;
    out.push({ 'رقم الصنف': String(code).trim(), 'اسم المنتج': txt_(j['اسم المنتج']), 'الفعلي المتاح': numOrNull_(j['الفعلي المتاح']) });
  }
  if (!out.length) throw new Error('❌ ملف المخزون مفيهوش أي صنف — الجدول ما اتمسحش');
  return out;
}
