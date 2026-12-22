-- 📥 استقبال ملفات الدرايف من Google Apps Script مباشرة (بدل n8n على جهاز الشركة)
-- السكريبت بيقرا الإكسيل ويبعت الصفوف جاهزة؛ هنا بنكتبها في erp.* بنفس طريقة n8n بالظبط
-- الحماية: مفتاح سري بيتولّد جوه السكريبت نفسه ويتسجل مرة واحدة بس (erp_register) — محدش يشوفه

create table if not exists erp._ingest_key (
  id int primary key default 1 check (id = 1),
  hash text not null,
  created_at timestamptz not null default now()
);
create table if not exists erp.sync_log (
  id bigserial primary key,
  kind text not null,
  file text,
  file_modified timestamptz,
  rows int,
  status text not null,          -- ok | error
  msg text,
  at timestamptz not null default now()
);
create index if not exists sync_log_kind_at on erp.sync_log (kind, at desc);
alter table erp._ingest_key enable row level security;
alter table erp.sync_log enable row level security;
revoke all on erp._ingest_key, erp.sync_log from public, anon, authenticated;

create or replace function erp.key_ok(p_key text) returns boolean language sql stable security definer set search_path = erp as $$
  select coalesce(length(p_key) >= 32 and exists (select 1 from erp._ingest_key where hash = encode(sha256(convert_to(p_key, 'UTF8')), 'hex')), false)
$$;

-- تسجيل المفتاح: أول مرة بس، وبعدها مقفول
create or replace function public.erp_register(p_key text) returns jsonb
language plpgsql security definer set search_path = erp as $$
begin
  if coalesce(length(p_key), 0) < 32 then return jsonb_build_object('ok', false, 'error', 'short key'); end if;
  if exists (select 1 from erp._ingest_key) then
    return jsonb_build_object('ok', erp.key_ok(p_key), 'error', case when erp.key_ok(p_key) then null else 'already registered' end);
  end if;
  insert into erp._ingest_key (hash) values (encode(sha256(convert_to(p_key, 'UTF8')), 'hex'));
  return jsonb_build_object('ok', true);
end $$;

-- كتابة دفعة صفوف
-- p_kind: cash | invoices | cheque_coll | cheques | journal | balances | stock
-- الجداول اللي بتتمسح وتتكتب من جديد (cheques/balances/stock) لازم تيجي في نداء واحد
create or replace function public.erp_ingest(p_key text, p_kind text, p_rows jsonb) returns jsonb
language plpgsql security definer set search_path = erp, public as $$
declare n int;
begin
  if not erp.key_ok(p_key) then return jsonb_build_object('ok', false, 'error', 'bad key'); end if;
  if jsonb_typeof(p_rows) <> 'array' then return jsonb_build_object('ok', false, 'error', 'rows must be array'); end if;

  if p_kind = 'cash' then
    insert into erp.cash_collections ("كود العميل","اسم العميل","مبلغ العملة","مدين","النص","تاريخ التحصيل","التاريخ الأصلي","رقم الإيصال","نوع الدفع",unique_key)
    select "كود العميل","اسم العميل","مبلغ العملة","مدين","النص","تاريخ التحصيل","التاريخ الأصلي","رقم الإيصال","نوع الدفع",unique_key
      from jsonb_populate_recordset(null::erp.cash_collections, p_rows)
    on conflict (unique_key) do update set "اسم العميل" = excluded."اسم العميل", "مبلغ العملة" = excluded."مبلغ العملة", "مدين" = excluded."مدين",
      "النص" = excluded."النص", "تاريخ التحصيل" = excluded."تاريخ التحصيل", "التاريخ الأصلي" = excluded."التاريخ الأصلي",
      "رقم الإيصال" = excluded."رقم الإيصال", "نوع الدفع" = excluded."نوع الدفع", updated_at = now();
  elsif p_kind = 'invoices' then
    insert into erp.invoices ("الفاتورة","رقم البيع","التاريخ","رقم الصنف","اسم الصنف","مجموعة الصنف","الكمية","سعر الوحدة","الخصم فى البلد بالعملة الافتراضية","المبلغ بالعملة الافتراضية","مجموعة العملاء","شريحة","حساب الفواتير","الأسم","رقم الحساب",unique_key)
    select "الفاتورة","رقم البيع","التاريخ","رقم الصنف","اسم الصنف","مجموعة الصنف","الكمية","سعر الوحدة","الخصم فى البلد بالعملة الافتراضية","المبلغ بالعملة الافتراضية","مجموعة العملاء","شريحة","حساب الفواتير","الأسم","رقم الحساب",unique_key
      from jsonb_populate_recordset(null::erp.invoices, p_rows)
    on conflict (unique_key) do nothing;
  elsif p_kind = 'cheque_coll' then
    insert into erp.cheque_collections ("حساب العميل","الأسم","مبلغ العملة","رقم الشيك","تاريخ الأستحقاق","تاريخ التحصيل","شريحة",unique_key)
    select "حساب العميل","الأسم","مبلغ العملة","رقم الشيك","تاريخ الأستحقاق","تاريخ التحصيل","شريحة",unique_key
      from jsonb_populate_recordset(null::erp.cheque_collections, p_rows)
    on conflict (unique_key) do update set "الأسم" = excluded."الأسم", "مبلغ العملة" = excluded."مبلغ العملة",
      "تاريخ الأستحقاق" = excluded."تاريخ الأستحقاق", "تاريخ التحصيل" = excluded."تاريخ التحصيل", "شريحة" = excluded."شريحة", updated_at = now();
  elsif p_kind = 'journal' then
    insert into erp.sales_journal ("الفاتورة","حساب الفاتورة","الاسم","أمر المبيعات","التاريخ","الإيصال","مبلغ الفاتورة","مجموعة العملاء","مجموعة العمولات",unique_key)
    select "الفاتورة","حساب الفاتورة","الاسم","أمر المبيعات","التاريخ","الإيصال","مبلغ الفاتورة","مجموعة العملاء","مجموعة العمولات",unique_key
      from jsonb_populate_recordset(null::erp.sales_journal, p_rows)
    on conflict (unique_key) do update set "حساب الفاتورة" = excluded."حساب الفاتورة", "الاسم" = excluded."الاسم", "التاريخ" = excluded."التاريخ",
      "الإيصال" = excluded."الإيصال", "مبلغ الفاتورة" = excluded."مبلغ الفاتورة", "مجموعة العملاء" = excluded."مجموعة العملاء",
      "مجموعة العمولات" = excluded."مجموعة العمولات", updated_at = now();
  elsif p_kind in ('cheques', 'balances', 'stock') then
    if jsonb_array_length(p_rows) = 0 then return jsonb_build_object('ok', false, 'error', 'empty file — table kept'); end if;
    if p_kind = 'cheques' then
      delete from erp.cheques where true;
      insert into erp.cheques ("كود العميل","الأسم","تعريف الشيك الخارجى","مبلغ العملة","الحالة","تاريخ الاستحقاق","أيام للاستحقاق","تاريخ آخر حركة","تم استلامه","الموقع","العملة","عدد الحركات",unique_key)
      select "كود العميل","الأسم","تعريف الشيك الخارجى","مبلغ العملة","الحالة","تاريخ الاستحقاق","أيام للاستحقاق","تاريخ آخر حركة","تم استلامه","الموقع","العملة","عدد الحركات",unique_key
        from jsonb_populate_recordset(null::erp.cheques, p_rows);
    elsif p_kind = 'balances' then
      delete from erp.customer_balances where true;
      insert into erp.customer_balances ("حساب العميل","الاسم","الرصيد الافتتاحي","مدين","رصيد الإقفال")
      select "حساب العميل","الاسم","الرصيد الافتتاحي","مدين","رصيد الإقفال" from jsonb_populate_recordset(null::erp.customer_balances, p_rows);
    else
      delete from erp.stock where true;
      insert into erp.stock ("رقم الصنف","اسم المنتج","الفعلي المتاح")
      select "رقم الصنف","اسم المنتج","الفعلي المتاح" from jsonb_populate_recordset(null::erp.stock, p_rows);
    end if;
  else
    return jsonb_build_object('ok', false, 'error', 'unknown kind');
  end if;
  get diagnostics n = row_count;
  return jsonb_build_object('ok', true, 'written', n);
end $$;

create or replace function public.erp_log(p_key text, p_kind text, p_file text, p_modified timestamptz, p_rows int, p_status text, p_msg text) returns jsonb
language plpgsql security definer set search_path = erp as $$
begin
  if not erp.key_ok(p_key) then return jsonb_build_object('ok', false, 'error', 'bad key'); end if;
  insert into erp.sync_log (kind, file, file_modified, rows, status, msg)
  values (left(p_kind, 40), left(p_file, 300), p_modified, p_rows, case when p_status = 'ok' then 'ok' else 'error' end, left(p_msg, 2000));
  delete from erp.sync_log where at < now() - interval '60 days';
  return jsonb_build_object('ok', true);
end $$;

-- 🕒 آخر تحديث لكل ملف (للتطبيق) — مواعيد بس، من غير أي بيانات
create or replace function public.field_sync_status() returns jsonb
language sql stable security definer set search_path = erp as $$
  select coalesce(jsonb_object_agg(kind, jsonb_build_object('at', at, 'file_modified', file_modified, 'status', status, 'rows', rows,
           'last_ok', (select max(l2.at) from erp.sync_log l2 where l2.kind = x.kind and l2.status = 'ok'))), '{}')
    from (select distinct on (kind) kind, at, file_modified, status, rows from erp.sync_log order by kind, at desc) x
$$;

revoke all on function public.erp_register(text), public.erp_ingest(text, text, jsonb),
  public.erp_log(text, text, text, timestamptz, int, text, text), public.field_sync_status(), erp.key_ok(text) from public;
grant execute on function public.erp_register(text), public.erp_ingest(text, text, jsonb),
  public.erp_log(text, text, text, timestamptz, int, text, text), public.field_sync_status() to anon, authenticated;

-- 🧪 تجربة من غير كتابة: كام مفتاح من الملف موجود بالفعل
-- (التعريف الكامل اتطبّق في migration erp_ingest_check) ، ومفتاح التشغيل: erp._ingest_key.enabled + public.erp_enabled(p_key)
