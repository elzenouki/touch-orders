-- 📊 تقارير التطبيق من Supabase (بدل n8n على جهاز الشركة)
-- نفس منطق فلو «تقارير التطبيق — من الجهاز» و«فواتير التاجر» بالظبط، بس بيقرا من جداول erp.*
-- التطبيق بيكلم public.field_reports(b) و public.field_invoices(b) — نفس شكل الطلب والرد اللي كان n8n بيرجّعه

-- ===== أدوات =====
-- نفس norm() اللي في n8n: بيشيل التشكيل وعلامات الاتجاه ويوحّد الألف والياء والتاء المربوطة
create or replace function erp.nk(t text) returns text language sql immutable as $$
  select lower(btrim(regexp_replace(
    translate(regexp_replace(coalesce(t, ''), '[\u200e\u200f\u202a-\u202e\u064b-\u0652\u0640]', '', 'g'), 'إأآىة', 'ااايه'),
    '\s+', ' ', 'g')))
$$;

create or replace function erp.sec_of(g text) returns text language sql immutable as $$
  select case when erp.nk(g) ~ 'جمل' then 'جملة' when erp.nk(g) ~ 'قطاع' then 'قطاعي'
              when erp.nk(g) ~ 'ماركت' then 'ماركت' when erp.nk(g) ~ 'خاص' then 'خاص' else 'أخرى' end
$$;

-- قسم كل حساب: آخر «مجموعة عملاء» في اليومية، وإلا 2025
create or replace view erp.v_acct_sec as
select distinct on (a) a, erp.sec_of(g) as sec from (
  select trim("حساب الفاتورة") a, "مجموعة العملاء" g, "التاريخ" d, 1 pri from erp.sales_journal where coalesce("مجموعة العملاء", '') <> ''
  union all
  select trim("حساب العميل"), "مجموعة العملاء", "التاريخ", 0 from erp.invoices_2025 where coalesce("مجموعة العملاء", '') <> ''
) x order by a, pri desc, d desc nulls last;

-- مندوب كل حساب في السيستم: من اليومية، وإلا 2025
create or replace view erp.v_acct_rep as
select distinct on (a) a, rep from (
  select trim("حساب الفاتورة") a, trim("مجموعة العمولات") rep, "التاريخ" d, 1 pri from erp.sales_journal where coalesce(trim("مجموعة العمولات"), '') <> ''
  union all
  select trim("حساب العميل"), trim("شريحة"), "التاريخ", 0 from erp.invoices_2025 where coalesce(trim("شريحة"), '') <> ''
) x order by a, pri desc, d desc nulls last;

-- حساب السيستم من اسم العميل (للأرصدة اللي من غير كود)
create or replace view erp.v_name_acct as
select distinct on (k) k, a from (
  select erp.nk("الاسم") k, trim("حساب الفاتورة") a, 1 pri from erp.sales_journal where coalesce("الاسم", '') <> '' and coalesce(trim("حساب الفاتورة"), '') <> ''
  union all
  select erp.nk("الاسم"), trim("حساب العميل"), 0 from erp.invoices_2025 where coalesce("الاسم", '') <> '' and coalesce(trim("حساب العميل"), '') <> ''
) x order by k, pri desc;

-- اسم المندوب في السيستم ← اسمه في التطبيق
create or replace function erp.app_rep(sys text) returns text language sql stable as $$
  select coalesce((select r.name from public.reps r where erp.nk(r.name) = erp.nk(sys) limit 1), nullif(sys, ''))
$$;
create or replace function erp.is_wh(n text) returns boolean language sql stable as $$
  select coalesce(n, '') <> '' and exists (select 1 from public.reps r where r.role = 'warehouse' and erp.nk(r.name) = erp.nk(n))
$$;

-- ===== التقارير =====
create or replace function public.field_reports(b jsonb) returns jsonb
language plpgsql security definer set search_path = public, erp as $$
#variable_conflict use_column
declare
  e     text := lower(trim(coalesce(b->>'e', '')));
  p     text := trim(coalesce(b->>'p', ''));
  kind  text := trim(coalesce(b->>'kind', ''));
  act   text := coalesce(b->>'act', '');
  me    public.reps;
  adm   boolean;
  mk    text;
  res   jsonb;
  q     text;
  n     numeric;
  i     bigint;
  acct  text;
  code  text;
  img   text;
  uid   text;
  dfrom date; dto date;
  accts text[];
  days  int;
  ok_   jsonb;
  lpm   text;
begin
  if e = '' or p = '' then return jsonb_build_object('ok', false, 'error', 'سجّل دخول تاني'); end if;
  select * into me from public.reps r where lower(trim(r.email)) = e and trim(r.pin) = p limit 1;
  if me.id is null then return jsonb_build_object('ok', false, 'error', 'سجّل دخول تاني'); end if;
  if kind not in ('perf', 'overdue', 'custsales', 'cheques', 'stock', 'fchq', 'syscodes', 'cacc', 'sprice', 'loss', 'aging', 'lastprice', 'staleitems', 'cashflow') then
    return jsonb_build_object('ok', false, 'error', 'طلب غير معروف');
  end if;
  adm := e = public.c_owner() or coalesce(me.is_admin, false);
  mk  := erp.nk(me.name);

  -- 📈 البيع والتحصيل: كل مندوب كل شهر (آخر 13 شهر) — الجملة وخاص بس
  if kind = 'perf' then
    with ev as (
      select trim(j."مجموعة العمولات") rep, j."التاريخ" d, 'sales' k, j."مبلغ الفاتورة" amt,
             case when coalesce(j."مجموعة العملاء", '') <> '' then erp.sec_of(j."مجموعة العملاء") else s.sec end sec
        from erp.sales_journal j left join erp.v_acct_sec s on s.a = trim(j."حساب الفاتورة")
      union all
      select cr.rep, c."تاريخ التحصيل", 'cash', c."مبلغ العملة", s.sec
        from erp.cash_collections c left join erp.v_acct_rep cr on cr.a = trim(c."كود العميل") left join erp.v_acct_sec s on s.a = trim(c."كود العميل")
       where c."نوع الدفع" = 'نقدي'
      union all
      select trim(cq."شريحة"), cq."تاريخ التحصيل", 'cheque', cq."مبلغ العملة", s.sec
        from erp.cheque_collections cq left join erp.v_acct_sec s on s.a = trim(cq."حساب العميل")
    ), agg as (
      select rep, to_char(d, 'YYYY-MM') ym, coalesce(sec, 'أخرى') sec,
             round(coalesce(sum(amt) filter (where k = 'sales'), 0)) sales,
             round(coalesce(sum(amt) filter (where k = 'cash'), 0)) cash,
             round(coalesce(sum(amt) filter (where k = 'cheque'), 0)) cheque
        from ev
       where coalesce(rep, '') <> '' and rep !~* 'اجمالى|الأجمالى|الكلى|المجموعة'
         and d >= (date_trunc('month', current_date) - interval '12 months')::date and d <= current_date
         and (sec is null or sec in ('جملة', 'خاص'))
       group by 1, 2, 3
    )
    select coalesce(jsonb_agg(jsonb_build_object('rep', rep, 'ym', ym, 'sec', sec, 'sales', sales, 'cash', cash, 'cheque', cheque,
             'app', (select r.name from public.reps r where erp.nk(r.name) = erp.nk(agg.rep) limit 1))), '[]')
      into res from agg
     where not erp.is_wh(rep) and (adm or erp.nk(rep) = mk);
    return jsonb_build_object('ok', true, 'result', jsonb_build_object('synced_at', now(), 'rows', res));
  end if;

  -- ⏰ المتأخرات: رصيد الإقفال − مدين > 500
  if kind = 'overdue' then
    with bal as (
      select trim(coalesce(cb."الاسم", '')) nm, trim(coalesce(cb."حساب العميل", '')) code0,
             coalesce(cb."رصيد الإقفال", 0) - coalesce(cb."مدين", 0) amount
        from erp.customer_balances cb
    ), f as (
      select bal.*, na.a name_acct, coalesce(nullif(code0, ''), na.a, '') code1
        from bal left join erp.v_name_acct na on na.k = erp.nk(bal.nm)
       where nm <> '' and nm !~* 'اجمالى|الأجمالى|الكلى|المجموعة|إجمالي|اجمالي|مجموع|total' and amount > 500
    ), k as (
      select f.* from f
       where (f.name_acct is null or coalesce((select sec from erp.v_acct_sec s where s.a = f.name_acct), 'جملة') in ('جملة', 'خاص'))
         and (f.code1 = '' or coalesce((select sec from erp.v_acct_sec s where s.a = f.code1), 'جملة') in ('جملة', 'خاص'))
    ), j as (
      select k.*, c.code c_code, c.name c_name, c.phone, c.area, c.rep app_rep, ar.rep sys_rep0
        from k
        left join lateral (
          select * from public.customers c where (k.code1 <> '' and trim(c.code) = k.code1)
             or ((k.code1 = '' or not exists (select 1 from public.customers c2 where trim(c2.code) = k.code1)) and erp.nk(c.name) = erp.nk(k.nm))
           order by (trim(c.code) = k.code1) desc, c.id limit 1) c on true
        left join erp.v_acct_rep ar on ar.a = k.code1
    ), o as (
      select coalesce(nullif(code1, ''), c_code, '') code, coalesce(nullif(c_name, ''), nm) name, nm book_name, round(amount) amount,
             coalesce(phone, '') phone, coalesce(area, '') area, coalesce(app_rep, '') app_rep,
             case when code1 <> '' then coalesce(sys_rep0, '') else '' end sys_rep
        from j
    ), r as (
      select o.*, case when app_rep <> '' then erp.app_rep(app_rep) when sys_rep <> '' then erp.app_rep(sys_rep) else '' end rep from o
    )
    select coalesce(jsonb_agg(jsonb_build_object('code', code, 'name', name, 'book_name', book_name, 'amount', amount, 'phone', phone, 'area', area,
             'rep', nullif(rep, '')) order by amount desc), '[]')
      into res from r
     where not (erp.is_wh(app_rep) or erp.is_wh(sys_rep) or erp.is_wh(rep))
       and (adm or mk in (erp.nk(app_rep), erp.nk(sys_rep), erp.nk(rep)));
    return jsonb_build_object('ok', true, 'result', jsonb_build_object('synced_at', now(), 'rows', res));
  end if;

  -- 🧾 مبيعات العملاء
  if kind = 'custsales' then
    with a as (
      select trim("حساب الفاتورة") acct, "الاسم"::text nm, "مجموعة العمولات"::text rep, "مجموعة العملاء"::text grp, "التاريخ"::date d, "الفاتورة"::text inv, "مبلغ الفاتورة"::numeric v
        from erp.sales_journal
      union all
      select trim("حساب العميل"), "الاسم"::text, "شريحة"::text, "مجموعة العملاء"::text, "التاريخ"::date, "الفاتورة"::text, "المبلغ بالعملة الافتراضية"::numeric
        from erp.invoices_2025 where "التاريخ" < (select coalesce(min("التاريخ"), date '2100-01-01') from erp.sales_journal)
    ), bb as (
      select * from a where (grp is null or grp ~ 'جمل|خاص') and d is not null and v is not null and coalesce(acct, '') <> '' and d >= date_trunc('year', current_date) - interval '2 years'
    ), t as (select current_date td, date_trunc('year', current_date)::date y0),
    qa as (
      select trim("رقم الحساب"::text) acct, "مجموعة العملاء"::text grp, "التاريخ"::date d, "الكمية"::numeric q from erp.invoices
      union all
      select trim("حساب العميل"), "مجموعة العملاء"::text, "التاريخ"::date, "الكمية"::numeric from erp.invoices_2025
       where "التاريخ" < (select coalesce(min("التاريخ"), date '2100-01-01') from erp.invoices)
    ), qs as (
      select acct c,
        round(coalesce(sum(q) filter (where d >= y0), 0)) qytd,
        round(coalesce(sum(q) filter (where d >= y0 - interval '1 year' and d <= td - interval '1 year'), 0)) qlytd,
        round(coalesce(sum(q) filter (where d >= y0 - interval '1 year' and d < y0), 0)) qly,
        round(coalesce(sum(q) filter (where d > td - 365), 0)) qm12,
        round(coalesce(sum(q) filter (where d > td - 730 and d <= td - 365), 0)) qp12,
        round(coalesce(sum(q) filter (where d > td - 90), 0)) qm3,
        round(coalesce(sum(q) filter (where d > td - 180 and d <= td - 90), 0)) qp3
      from qa, t where (grp is null or grp ~ 'جمل|خاص') and d is not null and q is not null and coalesce(acct, '') <> '' and d >= date_trunc('year', current_date) - interval '2 years'
      group by acct
    ), m as (
      select bb.acct c,
        (array_agg(nm order by d desc) filter (where nm is not null and nm <> ''))[1] n,
        (array_agg(grp order by d desc) filter (where grp is not null and grp <> ''))[1] g,
        (array_agg(rep order by d desc) filter (where rep is not null and rep <> ''))[1] r,
        round(coalesce(sum(v) filter (where d >= y0), 0)) ytd,
        round(coalesce(sum(v) filter (where d >= y0 - interval '1 year' and d <= td - interval '1 year'), 0)) lytd,
        round(coalesce(sum(v) filter (where d >= y0 - interval '1 year' and d < y0), 0)) ly,
        round(coalesce(sum(v) filter (where d > td - 365), 0)) m12,
        round(coalesce(sum(v) filter (where d > td - 730 and d <= td - 365), 0)) p12,
        round(coalesce(sum(v) filter (where d > td - 90), 0)) m3,
        round(coalesce(sum(v) filter (where d > td - 180 and d <= td - 90), 0)) p3,
        round(-coalesce(sum(v) filter (where v < 0 and d >= y0), 0)) ret,
        count(distinct inv) filter (where v > 0 and d >= y0) ni,
        max(d) filter (where v > 0) last
      from bb, t group by bb.acct having sum(v) filter (where v > 0) > 0
    ), x as (
      select m.*, qs.qytd, qs.qlytd, qs.qly, qs.qm12, qs.qp12, qs.qm3, qs.qp3, erp.app_rep(m.r) app from m left join qs using (c)
    )
    select coalesce(jsonb_agg(jsonb_build_object('c', c, 'n', coalesce(n, ''), 'r', coalesce(app, ''), 'sys', coalesce(r, ''), 's', erp.sec_of(g),
             'ytd', ytd, 'lytd', lytd, 'ly', ly, 'm12', m12, 'p12', p12, 'm3', m3, 'p3', p3, 'ret', ret, 'ni', ni, 'last', coalesce(last::text, ''),
             'qytd', coalesce(qytd, 0), 'qlytd', coalesce(qlytd, 0), 'qly', coalesce(qly, 0), 'qm12', coalesce(qm12, 0), 'qp12', coalesce(qp12, 0),
             'qm3', coalesce(qm3, 0), 'qp3', coalesce(qp3, 0)) order by ytd desc), '[]')
      into res from x where adm or erp.nk(r) = mk or erp.nk(app) = mk;
    return jsonb_build_object('ok', true, 'result', jsonb_build_object('at', now(), 'rows', res));
  end if;

  -- 🏦 الشيكات
  if kind = 'cheques' then
    with g as (
      select distinct on (acct) acct, grp from (
        select trim("حساب الفاتورة"::text) acct, "مجموعة العملاء"::text grp, "التاريخ"::date d from erp.sales_journal where coalesce("مجموعة العملاء"::text, '') <> ''
        union all select trim("حساب العميل"::text), "مجموعة العملاء"::text, "التاريخ"::date from erp.invoices_2025 where coalesce("مجموعة العملاء"::text, '') <> ''
      ) x order by acct, d desc nulls last
    ), r as (
      select distinct on (acct) acct, rep from (
        select trim("حساب الفاتورة"::text) acct, "مجموعة العمولات"::text rep, "التاريخ"::date d from erp.sales_journal where coalesce("مجموعة العمولات"::text, '') <> ''
        union all select trim("حساب العميل"::text), "شريحة"::text, "تاريخ التحصيل"::date from erp.cheque_collections where coalesce("شريحة"::text, '') <> ''
        union all select trim("حساب العميل"::text), "شريحة"::text, "التاريخ"::date from erp.invoices_2025 where coalesce("شريحة"::text, '') <> ''
      ) x order by acct, d desc nulls last
    ), z as (
      select trim(c."كود العميل"::text) code, c."الأسم"::text name, c."تعريف الشيك الخارجى"::text no, c."مبلغ العملة" amt,
             c."الحالة"::text st, c."تاريخ الاستحقاق"::text due, c."تاريخ آخر حركة"::text moved, c."الموقع"::text loc, r.rep
        from erp.cheques c left join r on r.acct = trim(c."كود العميل"::text)
      union all
      select trim("حساب العميل"::text), "الأسم"::text, "رقم الشيك"::text, "مبلغ العملة", 'Collected',
             "تاريخ الأستحقاق"::text, "تاريخ التحصيل"::text, null, "شريحة"::text
        from erp.cheque_collections where "تاريخ التحصيل"::date >= current_date - 400
    ), y as (
      select z.*, erp.app_rep(rep) app, lower(replace(coalesce(st, ''), ' ', '')) s from z
       where coalesce(no, '') <> '' and not exists (select 1 from g where g.acct = z.code and g.grp !~ 'جمل|خاص')
    )
    select coalesce(jsonb_agg(jsonb_build_object('code', coalesce(code, ''), 'name', coalesce(name, ''), 'no', no, 'amt', coalesce(amt, 0), 'st', coalesce(st, ''),
             'cat', case when s ~ 'settled|honou?red|cleared|collected' and s !~ 'dishonou?red' then 'done' when s ~ 'dishonou?red|rejected|returned|bounced' then 'bounced' else 'pending' end,
             'where', case when s ~ 'undercollection' then 'bank' else 'safe' end,
             'due', coalesce(left(due, 10), ''), 'moved', coalesce(left(moved, 10), ''), 'loc', coalesce(loc, ''),
             'rep', coalesce(app, ''), 'sys', coalesce(rep, ''))), '[]')
      into res from y where adm or erp.nk(rep) = mk or erp.nk(app) = mk;
    return jsonb_build_object('ok', true, 'result', jsonb_build_object('synced_at', now(), 'rows', res));
  end if;

  -- 📦 المخزون: المدير العدد — المندوب متاح/غير متاح، والعدد بس لو 200 فما تحت
  if kind = 'stock' then
    select coalesce(jsonb_agg(case when adm or (qty > 0 and qty <= 200)
               then jsonb_build_object('code', code, 'name', coalesce(name, ''), 'ok', qty > 200, 'qty', round(qty))
               else jsonb_build_object('code', code, 'name', coalesce(name, ''), 'ok', qty > 200) end order by name), '[]'),
           max(up)
      into res, q
      from (select trim("رقم الصنف"::text) code, "اسم المنتج"::text name, coalesce("الفعلي المتاح", 0) qty, updated_at::text up
              from erp.stock where coalesce(trim("رقم الصنف"::text), '') <> '') s;
    return jsonb_build_object('ok', true, 'result', jsonb_build_object('synced_at', q::timestamptz, 'limit', 200, 'rows', res));
  end if;

  -- 📸 صور الشيكات: add • list • photo
  if kind = 'fchq' then
    if act = 'add' then
      img := coalesce(b->>'img', '');
      if img !~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/=]+$' or length(img) > 4000000 then return jsonb_build_object('ok', false, 'error', 'صورة الشيك مش سليمة'); end if;
      n := case when coalesce(b->>'amt', '') ~ '^\s*[0-9]+(\.[0-9]+)?\s*$' then (b->>'amt')::numeric end;
      if n is null or n <= 0 or n > 1e9 then return jsonb_build_object('ok', false, 'error', 'مبلغ الشيك غلط'); end if;
      uid := left(regexp_replace(coalesce(b->>'uid', ''), '[^\w\-]', '', 'g'), 80);
      if uid = '' then return jsonb_build_object('ok', false, 'error', 'طلب ناقص'); end if;
      insert into erp.field_cheques (uid, req_id, rep, rep_email, customer_code, customer_name, cheque_no, bank, amount, due, photo, client_at)
      values (uid, left(b->>'req', 300), me.name, e, left(b->>'code', 300), left(b->>'name', 300), left(b->>'no', 300), left(b->>'bank', 300), n,
              case when coalesce(b->>'due', '') ~ '^\d{4}-\d{2}-\d{2}$' then (b->>'due')::date end, img, left(b->>'at', 300))
      on conflict (uid) do nothing returning id into i;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('id', i));
    elsif act = 'list' then
      select coalesce(jsonb_agg(jsonb_build_object('id', id, 'at', created_at, 'rep', coalesce(rep, ''), 'code', coalesce(customer_code, ''), 'name', coalesce(customer_name, ''),
               'no', coalesce(cheque_no, ''), 'bank', coalesce(bank, ''), 'amt', coalesce(amount, 0), 'due', coalesce(due::text, '')) order by id desc), '[]')
        into res from (select * from erp.field_cheques where adm or rep_email = e order by id desc limit 1000) x;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('rows', res));
    elsif act = 'photo' then
      select photo into img from erp.field_cheques
       where id = case when coalesce(b->>'id', '') ~ '^\d+$' then (b->>'id')::bigint end and (adm or rep_email = e);
      if img is null then return jsonb_build_object('ok', false, 'error', 'الصورة مش موجودة'); end if;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('img', img));
    end if;
    return jsonb_build_object('ok', false, 'error', 'طلب غير معروف');
  end if;

  -- 🔢 كود التطبيق ← كود السيستم
  if kind = 'syscodes' then
    select coalesce(jsonb_object_agg(code, trim(system_code)), '{}') into res from public.customers
     where system_code is not null and trim(system_code) <> '' and trim(system_code) <> trim(code) and (adm or erp.nk(rep) = mk);
    return jsonb_build_object('ok', true, 'result', jsonb_build_object('map', res));
  end if;

  -- 🗂 فتح حساب عميل
  if kind = 'cacc' then
    code := left(trim(coalesce(b->>'code', '')), 60);
    if act = 'doc_add' then
      img := coalesce(b->>'img', '');
      if img !~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/=]+$' or length(img) > 4000000 then return jsonb_build_object('ok', false, 'error', 'الصورة مش سليمة'); end if;
      uid := left(regexp_replace(coalesce(b->>'uid', ''), '[^\w\-]', '', 'g'), 80);
      if uid = '' or code = '' then return jsonb_build_object('ok', false, 'error', 'طلب ناقص'); end if;
      insert into erp.field_cust_docs (uid, rep, rep_email, customer_code, customer_name, label, photo)
      values (uid, me.name, e, code, left(b->>'name', 500), left(coalesce(nullif(b->>'label', ''), 'مستند'), 500), img) on conflict (uid) do nothing;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('done', true));
    end if;
    if not adm then return jsonb_build_object('ok', false, 'error', 'ده للمدير بس'); end if;
    if act = 'doc_list' then
      if code = '' then return jsonb_build_object('ok', false, 'error', 'طلب ناقص'); end if;
      select coalesce(jsonb_agg(jsonb_build_object('id', id, 'at', created_at, 'rep', coalesce(rep, ''), 'label', coalesce(label, '')) order by id), '[]')
        into res from erp.field_cust_docs where customer_code = code;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('rows', res));
    elsif act = 'doc_photo' then
      select photo into img from erp.field_cust_docs where id = case when coalesce(b->>'id', '') ~ '^\d+$' then (b->>'id')::bigint end;
      if img is null then return jsonb_build_object('ok', false, 'error', 'الصورة مش موجودة'); end if;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('img', img));
    elsif act = 'doc_del' then
      delete from erp.field_cust_docs where id = case when coalesce(b->>'id', '') ~ '^\d+$' then (b->>'id')::bigint end;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('done', true));
    elsif act = 'opened' then
      select coalesce(jsonb_agg(jsonb_build_object('code', code, 'at', at, 'docs', docs, 'form', form, 'name', coalesce(name, ''), 'rep', coalesce(rep, '')) order by at desc), '[]')
        into res from (
          select x.code, max(x.at) at, sum(x.docs)::int docs, bool_or(x.form) form, max(x.name) name, max(x.rep) rep from (
            select customer_code code, created_at at, 1 docs, false form, customer_name name, rep from erp.field_cust_docs
            union all select customer_code, updated_at, 0, true, null, null from erp.field_cust_acc) x
          group by x.code order by max(x.at) desc nulls last limit 300) y;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('rows', res));
    elsif act = 'acc_codes' then
      select coalesce(jsonb_agg(customer_code), '[]') into res from erp.field_cust_acc;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('codes', res));
    elsif act = 'acc_get' then
      if code = '' then return jsonb_build_object('ok', false, 'error', 'طلب ناقص'); end if;
      select jsonb_build_object('data', coalesce(data, '{}'), 'at', coalesce(updated_at::text, ''), 'by', coalesce(updated_by, '')) into res
        from erp.field_cust_acc where customer_code = code;
      return jsonb_build_object('ok', true, 'result', coalesce(res, jsonb_build_object('data', '{}'::jsonb, 'at', '', 'by', '')));
    elsif act = 'acc_save' then
      if code = '' then return jsonb_build_object('ok', false, 'error', 'طلب ناقص'); end if;
      begin ok_ := coalesce(nullif(b->>'data', ''), '{}')::jsonb; exception when others then return jsonb_build_object('ok', false, 'error', 'بيانات غلط'); end;
      select coalesce(jsonb_object_agg(k, left(coalesce(ok_->>k, ''), 300)), '{}') into res
        from unnest(array['company', 'company_address', 'class', 'discount', 'pay_terms', 'credit_limit', 'other_company', 'customer_name']) k;
      insert into erp.field_cust_acc (customer_code, data, updated_at, updated_by) values (code, res, now(), me.name)
      on conflict (customer_code) do update set data = excluded.data, updated_at = now(), updated_by = excluded.updated_by;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('done', true));
    elsif act = 'acc_del' then
      if code = '' then return jsonb_build_object('ok', false, 'error', 'طلب ناقص'); end if;
      delete from erp.field_cust_docs where customer_code = code;
      delete from erp.field_cust_acc where customer_code = code;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('done', true));
    end if;
    return jsonb_build_object('ok', false, 'error', 'طلب غير معروف');
  end if;

  -- 💲 الأسعار الخاصة (للمدير)
  if kind = 'sprice' then
    if not adm then return jsonb_build_object('ok', false, 'error', 'ده للمدير بس'); end if;
    acct := left(trim(coalesce(b->>'acct', '')), 40);
    if act = 'custs' then
      select coalesce(jsonb_agg(jsonb_build_object('acct', acct, 'name', coalesce(name, ''), 'items', items, 'last', coalesce(last, ''), 'saved', saved) order by added_at), '[]') into res from (
        select c.acct, coalesce(c.name, max(iv."الأسم"::text)) name, count(distinct iv."رقم الصنف") items, max(iv."التاريخ")::text last,
               (select count(*) from erp.field_special_prices sp where sp.acct = c.acct) saved, c.added_at
          from erp.field_special_cust c left join erp.invoices iv on trim(coalesce(iv."حساب الفواتير", iv."رقم الحساب")::text) = c.acct
         group by c.acct, c.name, c.added_at) x;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('rows', res));
    elsif act = 'search' then
      q := trim(coalesce(b->>'q', ''));
      if length(q) < 2 then return jsonb_build_object('ok', false, 'error', 'اكتب حرفين على الأقل'); end if;
      select coalesce(jsonb_agg(jsonb_build_object('acct', a, 'name', coalesce(name, ''), 'n', n, 'last', coalesce(last, '')) order by n desc), '[]') into res from (
        select trim(coalesce("حساب الفواتير", "رقم الحساب")::text) a, max("الأسم"::text) name, count(*) n, max("التاريخ")::text last
          from erp.invoices where "الأسم"::text ilike '%' || left(q, 300) || '%' or trim(coalesce("حساب الفواتير", "رقم الحساب")::text) = q
         group by 1 order by 3 desc limit 30) x where a is not null;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('rows', res));
    elsif act = 'pin' then
      if acct = '' then return jsonb_build_object('ok', false, 'error', 'طلب ناقص'); end if;
      insert into erp.field_special_cust (acct, name) values (acct, left(b->>'name', 300)) on conflict (acct) do update set name = excluded.name;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('done', true));
    elsif act = 'unpin' then
      if acct = '' then return jsonb_build_object('ok', false, 'error', 'طلب ناقص'); end if;
      delete from erp.field_special_cust where field_special_cust.acct = left(trim(coalesce(b->>'acct', '')), 40);
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('done', true));
    elsif act = 'items' then
      if acct = '' then return jsonb_build_object('ok', false, 'error', 'طلب ناقص'); end if;
      with l as (
        select trim("رقم الصنف"::text) code, "اسم الصنف"::text item, "التاريخ" d, "الكمية" qty, "سعر الوحدة" up,
               case when coalesce("الكمية", 0) > 0 then "المبلغ بالعملة الافتراضية" / "الكمية" end net
          from erp.invoices where trim(coalesce("حساب الفواتير", "رقم الحساب")::text) = acct and coalesce("الكمية", 0) > 0 and "التاريخ" >= current_date - 400
      ), s as (
        select code, max(item) item, count(*) n, sum(qty) qty, max(d)::text last, (array_agg(up order by d desc))[1] last_up,
               (array_agg(round(net, 2) order by d desc))[1] last_net, min(up) min_up, max(up) max_up from l group by code
      ), x as (
        select coalesce(s.code, sp.code) code, coalesce(s.item, sp.item) item, s.n, s.qty, s.last, s.last_up, s.last_net, s.min_up, s.max_up,
               sp.price, sp.note, sp.updated_at::text saved_at, sp.updated_by saved_by
          from s full join (select * from erp.field_special_prices pp where pp.acct = left(trim(coalesce(b->>'acct', '')), 40)) sp on sp.code = s.code
      )
      select coalesce(jsonb_agg(jsonb_build_object('code', code, 'item', coalesce(item, ''), 'n', n, 'qty', qty, 'last', coalesce(last, ''), 'last_up', last_up, 'last_net', last_net,
               'min_up', min_up, 'max_up', max_up, 'price', price, 'note', coalesce(note, ''), 'saved_at', coalesce(saved_at, ''), 'saved_by', coalesce(saved_by, ''))
               order by last desc nulls first, item), '[]') into res from x where code is not null;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('rows', res));
    elsif act = 'save' then
      code := left(trim(coalesce(b->>'code', '')), 40);
      if acct = '' or code = '' then return jsonb_build_object('ok', false, 'error', 'طلب ناقص'); end if;
      q := regexp_replace(coalesce(b->>'price', ''), '[^\d.]', '', 'g');
      if trim(coalesce(b->>'price', '')) = '' then n := null;
      elsif q ~ '^\d+(\.\d+)?$' and q::numeric < 1e8 then n := q::numeric;
      else return jsonb_build_object('ok', false, 'error', 'السعر غلط'); end if;
      if n is null and trim(coalesce(b->>'note', '')) = '' then
        delete from erp.field_special_prices where field_special_prices.acct = left(trim(coalesce(b->>'acct', '')), 40) and field_special_prices.code = left(trim(coalesce(b->>'code', '')), 40);
      else
        insert into erp.field_special_prices (acct, code, item, price, note, updated_at, updated_by)
        values (acct, code, left(b->>'item', 300), n, left(b->>'note', 300), now(), me.name)
        on conflict (acct, code) do update set item = excluded.item, price = excluded.price, note = excluded.note, updated_at = now(), updated_by = excluded.updated_by;
      end if;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('done', true));
    end if;
    return jsonb_build_object('ok', false, 'error', 'طلب غير معروف');
  end if;

  -- 📉 الفاقد (للمدير)
  if kind = 'loss' then
    if not adm then return jsonb_build_object('ok', false, 'error', 'ده للمدير بس'); end if;
    if coalesce(b->>'from', '') !~ '^\d{4}-\d{2}-\d{2}$' or coalesce(b->>'to', '') !~ '^\d{4}-\d{2}-\d{2}$' then
      return jsonb_build_object('ok', false, 'error', 'التاريخ غلط');
    end if;
    dfrom := (b->>'from')::date; dto := (b->>'to')::date;
    select array_agg(distinct x) into accts from (
      select trim(x) x from unnest(string_to_array(coalesce(b->>'accts', ''), ',')) x) y where x ~ '^[0-9A-Za-z\-]{1,30}$';
    if accts is null then return jsonb_build_object('ok', true, 'result', jsonb_build_object('rows', '[]'::jsonb)); end if;
    accts := accts[1:3000];
    select coalesce(jsonb_agg(jsonb_build_array(a, d, coalesce(inv, ''), c, coalesce(nm, ''), coalesce(qq, 0), pp) order by a, d), '[]') into res from (
      select trim(coalesce("حساب الفواتير", "رقم الحساب")::text) a, "التاريخ"::text d, "الفاتورة"::text inv, trim("رقم الصنف"::text) c, "اسم الصنف"::text nm, "الكمية" qq,
             round(case when coalesce("الكمية", 0) > 0 then "المبلغ بالعملة الافتراضية" / "الكمية" end, 2) pp
        from erp.invoices
       where trim(coalesce("حساب الفواتير", "رقم الحساب")::text) = any(accts) and "التاريخ" >= dfrom and "التاريخ" <= dto + 12 and coalesce("الكمية", 0) > 0) x;
    return jsonb_build_object('ok', true, 'result', jsonb_build_object('rows', res));
  end if;

  -- ⏳ الأرصدة وعمرها (للمدير)
  if kind = 'aging' then
    if not adm then return jsonb_build_object('ok', false, 'error', 'ده للمدير بس'); end if;
    with bal as (
      select trim("حساب العميل") a, max("الاسم") n, sum("رصيد الإقفال") b, max(updated_at) up
        from erp.customer_balances where coalesce(trim("حساب العميل"), '') <> '' group by 1 having sum("رصيد الإقفال") > 500
    ), inv as (
      select trim("حساب الفاتورة") a, "الفاتورة" f, "التاريخ" d, sum("مبلغ الفاتورة") v from erp.sales_journal group by 1, 2, 3 having sum("مبلغ الفاتورة") > 0
      union all
      select trim("حساب العميل"), "الفاتورة", "التاريخ", sum("مبلغ الفاتورة") from erp.sales_journal_2025 where "التاريخ" < '2026-01-01' group by 1, 2, 3 having sum("مبلغ الفاتورة") > 0
    ), cum as (
      select iv.a, iv.d, iv.v, sum(iv.v) over (partition by iv.a order by iv.d desc, iv.f desc rows unbounded preceding) c from inv iv join bal using (a)
    ), info as (
      select distinct on (a) a, rep, grp from (
        select trim("حساب الفاتورة") a, "مجموعة العمولات" rep, "مجموعة العملاء" grp, "التاريخ" d from erp.sales_journal where coalesce("مجموعة العمولات", '') <> ''
        union all
        select trim("حساب العميل"), "شريحة", "مجموعة العملاء", "التاريخ" from erp.invoices_2025 where coalesce("شريحة", '') <> ''
      ) z order by a, d desc
    ), x as (
      select bb.a, bb.n, round(bb.b) b,
        (select min(cum.d) from cum where cum.a = bb.a and cum.c - cum.v < bb.b)::text od,
        (select max(cum.d) from cum where cum.a = bb.a)::text ld,
        (select coalesce(sum(cum.v), 0) from cum where cum.a = bb.a) >= bb.b "full",
        info.rep, info.grp, bb.up
      from bal bb left join info using (a)
    )
    select coalesce(jsonb_agg(jsonb_build_array(a, coalesce(n, ''), coalesce(b, 0), left(od, 10), left(ld, 10), case when "full" then 1 else 0 end,
             coalesce(erp.app_rep(rep), ''), coalesce(grp, '')) order by b desc), '[]'), max(up)::text
      into res, q from x;
    return jsonb_build_object('ok', true, 'result', jsonb_build_object('up', q, 'rows', res));
  end if;

  -- 🏷 آخر سعر
  if kind = 'lastprice' then
    lpm := coalesce(b->>'mode', ''); code := trim(coalesce(b->>'key', ''));
    if lpm not in ('list', 'cust', 'item') then return jsonb_build_object('ok', false, 'error', 'طلب غير معروف'); end if;
    if not adm and lpm <> 'cust' then return jsonb_build_object('ok', false, 'error', 'ده للمدير بس'); end if;
    if lpm <> 'list' and code !~ '^[0-9A-Za-z\-_.]{1,30}$' then return jsonb_build_object('ok', false, 'error', 'الكود غلط'); end if;
    create temp table if not exists _lp (a text, n text, r text, d date, inv text, c text, it text, q numeric, p numeric, v numeric) on commit drop;
    truncate _lp;
    insert into _lp
      select * from (
        select trim(coalesce("حساب الفواتير", "رقم الحساب")::text) a, "الأسم"::text n, "شريحة"::text r, "التاريخ"::date d, "الفاتورة"::text inv,
               trim("رقم الصنف"::text) c, "اسم الصنف"::text it, "الكمية"::numeric q, "سعر الوحدة"::numeric p, "المبلغ بالعملة الافتراضية"::numeric v from erp.invoices
        union all
        select trim("حساب العميل"::text), "الاسم"::text, "شريحة"::text, "التاريخ"::date, "الفاتورة"::text, trim("رقم الصنف"::text), "اسم الصنف"::text,
               "الكمية"::numeric, "سعر الوحدة"::numeric, "المبلغ بالعملة الافتراضية"::numeric from erp.invoices_2025
         where "التاريخ" < (select coalesce(min("التاريخ"), date '2100-01-01') from erp.invoices)
      ) l where l.q > 0 and l.p > 0 and l.d is not null and coalesce(l.a, '') <> '' and coalesce(l.c, '') <> ''
        and (lpm = 'list' or (lpm = 'cust' and l.a = code) or (lpm = 'item' and l.c = code));
    if lpm = 'list' then
      select jsonb_build_object(
        'c', (select jsonb_agg(jsonb_build_array(a, n, r) order by n) from (select distinct on (a) a, n, r from _lp order by a, d desc) x),
        'i', (select jsonb_agg(jsonb_build_array(c, it) order by it) from (select distinct on (c) c, it from _lp order by c, d desc) y)) into res;
    else
      with rr as (
        select a, n, r, c, it, d, inv, q qq, p, round(v / q, 2) np,
               row_number() over (partition by case when lpm = 'cust' then c else a end order by d desc, inv desc) rn,
               count(*) over (partition by case when lpm = 'cust' then c else a end) times,
               sum(q) over (partition by case when lpm = 'cust' then c else a end) tq,
               case when lpm = 'cust' then c else a end pk
          from _lp
      )
      select jsonb_build_object('rows', (select jsonb_agg(jsonb_build_array(a, n, r, c, it, d::text, inv, qq, p, np, times, tq,
               (select jsonb_build_array(z.d::text, z.p, z.np) from rr z where z.pk = rr.pk and z.rn = 2)) order by d desc) from rr where rn = 1)) into res;
    end if;
    return jsonb_build_object('ok', true, 'result', jsonb_build_object('mode', lpm) || coalesce(res, '{}'));
  end if;

  -- 🚫 الأصناف اللي العميل مش بياخدها
  if kind = 'staleitems' then
    code := left(trim(coalesce(b->>'code', '')), 60);
    if code = '' then return jsonb_build_object('ok', false, 'error', 'طلب ناقص'); end if;
    days := greatest(30, least(365, coalesce(case when coalesce(b->>'days', '') ~ '^\d+$' then (b->>'days')::int end, 90)));
    with l as (
      select trim(coalesce("حساب الفواتير", "رقم الحساب")::text) a, "التاريخ"::date d, trim("رقم الصنف"::text) c, "اسم الصنف"::text it, "الكمية"::numeric q from erp.invoices
      union all
      select trim("حساب العميل"::text), "التاريخ"::date, trim("رقم الصنف"::text), "اسم الصنف"::text, "الكمية"::numeric from erp.invoices_2025
       where "التاريخ" < (select coalesce(min("التاريخ"), date '2100-01-01') from erp.invoices)
    ), g as (select * from l where q > 0 and coalesce(a, '') <> '' and a = code)
    select coalesce(jsonb_agg(jsonb_build_object('code', c, 'item', coalesce(item, ''), 'last', coalesce(left(last, 10), ''), 'times', times, 'qty', coalesce(qty, 0)) order by last asc nulls first), '[]')
      into res from (select c, max(it) item, max(d)::text last, count(*) times, sum(q) qty from g group by c having max(d) <= current_date - days) x;
    return jsonb_build_object('ok', true, 'result', jsonb_build_object('rows', res));
  end if;

  -- 💰 التحصيل المتوقع (للمدير)
  if kind = 'cashflow' then
    if not adm then return jsonb_build_object('ok', false, 'error', 'ده للمدير بس'); end if;
    act := coalesce(nullif(act, ''), 'list');
    if act = 'setdays' then
      acct := left(trim(coalesce(b->>'acct', '')), 40);
      if acct = '' then return jsonb_build_object('ok', false, 'error', 'طلب ناقص'); end if;
      if trim(coalesce(b->>'days', '')) = '' then
        delete from erp.field_credit_days where field_credit_days.acct = left(trim(coalesce(b->>'acct', '')), 40);
      else
        days := case when trim(b->>'days') ~ '^\d+$' then trim(b->>'days')::int end;
        if days is null or days < 0 or days > 365 then return jsonb_build_object('ok', false, 'error', 'عدد الأيام لازم يبقى من 0 لـ 365'); end if;
        insert into erp.field_credit_days (acct, name, days, updated_at, updated_by) values (acct, left(b->>'name', 200), days, now(), me.name)
        on conflict (acct) do update set name = excluded.name, days = excluded.days, updated_at = now(), updated_by = excluded.updated_by;
      end if;
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('done', true));
    elsif act <> 'list' then
      return jsonb_build_object('ok', false, 'error', 'طلب غير معروف');
    end if;
    with bal as (
      select trim("حساب العميل") a, max("الاسم") n, sum("رصيد الإقفال") b, max(updated_at) up
        from erp.customer_balances where coalesce(trim("حساب العميل"), '') <> '' group by 1 having sum("رصيد الإقفال") > 500
    ), inv as (
      select trim("حساب الفاتورة") a, "الفاتورة"::text f, "التاريخ"::date d, sum("مبلغ الفاتورة") v from erp.sales_journal group by 1, 2, 3 having sum("مبلغ الفاتورة") > 0
      union all
      select trim("حساب العميل"), "الفاتورة"::text, "التاريخ"::date, sum("مبلغ الفاتورة") from erp.sales_journal_2025 where "التاريخ" < '2026-01-01' group by 1, 2, 3 having sum("مبلغ الفاتورة") > 0
    ), cum as (
      select iv.a, iv.f, iv.d, iv.v, sum(iv.v) over (partition by iv.a order by iv.d desc, iv.f desc rows unbounded preceding) c from inv iv join bal using (a)
    ), op as (
      select cum.a, cum.f, cum.d, round(least(cum.v, bal.b - (cum.c - cum.v))) o from cum join bal using (a) where cum.c - cum.v < bal.b
    ), ln as (
      select "الفاتورة"::text f, trim(coalesce("حساب الفواتير", "رقم الحساب")::text) a, max("التاريخ")::date d,
             sum("الكمية"::numeric * "سعر الوحدة"::numeric) g, sum("المبلغ بالعملة الافتراضية"::numeric) n
        from erp.invoices where coalesce("الكمية", 0) > 0 and coalesce("سعر الوحدة", 0) > 0 group by 1, 2
      union all
      select "الفاتورة"::text, trim("حساب العميل"::text), max("التاريخ")::date, sum("الكمية"::numeric * "سعر الوحدة"::numeric), sum("المبلغ بالعملة الافتراضية"::numeric)
        from erp.invoices_2025 where coalesce("الكمية", 0) > 0 and coalesce("سعر الوحدة", 0) > 0
         and "التاريخ" < (select coalesce(min("التاريخ"), date '2100-01-01') from erp.invoices) group by 1, 2
    ), dp as (
      select f, a, d, case when g > 0 then round(100 * (1 - n / g), 1) end p from ln
    ), us as (
      select a, mode() within group (order by round(p)) u from dp where p is not null and d >= current_date - 365 group by a
    ), opx as (
      select op.a, op.f, op.d, op.o, x.p from op left join (select f, max(p) p from dp group by f) x using (f)
    ), oj as (
      select a, jsonb_agg(jsonb_build_array(d::text, f, o, p) order by d, f) j from opx group by a
    ), info as (
      select distinct on (a) a, rep, grp from (
        select trim("حساب الفاتورة") a, "مجموعة العمولات" rep, "مجموعة العملاء" grp, "التاريخ" d from erp.sales_journal where coalesce("مجموعة العمولات", '') <> ''
        union all
        select trim("حساب العميل"), "شريحة", "مجموعة العملاء", "التاريخ" from erp.invoices_2025 where coalesce("شريحة", '') <> ''
      ) z order by a, d desc
    ), x as (
      select bb.a, bb.n, round(bb.b) b, bb.up, info.rep, info.grp, us.u, cd.days, oj.j
        from bal bb left join info using (a) left join us using (a) left join oj using (a) left join erp.field_credit_days cd on cd.acct = bb.a
    )
    select coalesce(jsonb_agg(jsonb_build_array(a, coalesce(n, ''), coalesce(b, 0), coalesce(erp.app_rep(rep), ''), coalesce(grp, ''), u, days, coalesce(j, '[]')) order by b desc), '[]'),
           max(up)::text
      into res, q from x;
    return jsonb_build_object('ok', true, 'result', jsonb_build_object('up', q, 'rows', res));
  end if;

  return jsonb_build_object('ok', false, 'error', 'طلب غير معروف');
end $$;

-- ===== 📄 فواتير التاجر =====
-- sum = مبيعات بالشهر • pdf = بيانات الفاتورة (التطبيق بيعمل الـ PDF بنفسه) • غير كده = قايمة آخر 12 شهر
create or replace function public.field_invoices(b jsonb) returns jsonb
language plpgsql security definer set search_path = public, erp as $$
#variable_conflict use_column
declare
  acc  jsonb;
  a    text;
  res  jsonb;
  pinv text := left(trim(coalesce(b->>'inv', '')), 60);
  cnt  int := least(greatest(coalesce(case when coalesce(b->>'n', '') ~ '^\d+$' then (b->>'n')::int end, 1), 1), 10);
begin
  acc := public.invoice_access(b->>'e', b->>'p', b->>'acct');
  if coalesce((acc->>'ok')::boolean, false) is not true then
    return jsonb_build_object('ok', false, 'error', coalesce(acc->>'error', 'مش مسموح'));
  end if;
  a := acc->>'acct';

  if coalesce(b->>'sum', '') = '1' then
    with x as (
      select "التاريخ"::date d, "الفاتورة"::text inv, "مبلغ الفاتورة"::numeric v from erp.sales_journal where trim("حساب الفاتورة") = a
      union all
      select "التاريخ"::date, "الفاتورة"::text, "المبلغ بالعملة الافتراضية"::numeric from erp.invoices_2025 where trim("حساب العميل") = a
         and "التاريخ" < (select coalesce(min("التاريخ"), date '2100-01-01') from erp.sales_journal)
    ), m as (
      select to_char(d, 'YYYY-MM') ym, round(coalesce(sum(v), 0)) sales, round(-coalesce(sum(v) filter (where v < 0), 0)) ret,
             count(distinct inv) filter (where v > 0) n
        from x where d is not null and v is not null group by 1
    )
    select coalesce(jsonb_agg(jsonb_build_object('ym', ym, 'sales', sales, 'ret', ret, 'n', n) order by ym), '[]') into res from m where sales <> 0 or ret <> 0;
    return jsonb_build_object('ok', true, 'acct', a, 'name', acc->>'name', 'months', res);
  end if;

  if coalesce(b->>'pdf', '') = '1' then
    with r as (
      select * from erp.invoices where "رقم الحساب"::text = a and "التاريخ" >= current_date - 365 and "المبلغ بالعملة الافتراضية" > 0
    ), h as (
      select trim("الفاتورة") no, max("التاريخ") d, (array_agg(trim(coalesce("رقم البيع", '')) order by "التاريخ" desc))[1] so
        from r where coalesce(trim("الفاتورة"), '') <> '' and "التاريخ" is not null group by 1
    ), pick as (
      select * from h where pinv = '' or no = pinv order by d desc limit case when pinv = '' then cnt else 1 end
    )
    select jsonb_build_object(
      'ok', true, 'customerCode', a,
      'customerName', coalesce((select "الأسم" from r limit 1), 'غير موجود'),
      'salesRep', coalesce((select "شريحة" from r limit 1), '-'),
      'invoices', coalesce((select jsonb_agg(jsonb_build_object('no', pick.no, 'date', to_char(pick.d, 'DD/MM/YYYY'), 'so', pick.so,
          'lines', (select coalesce(jsonb_agg(jsonb_build_object('id', trim(coalesce(l."رقم الصنف", '')), 'name', trim(coalesce(l."اسم الصنف", '')),
                     'qty', coalesce(l."الكمية", 0), 'price', coalesce(l."سعر الوحدة", 0), 'amount', coalesce(l."المبلغ بالعملة الافتراضية", 0),
                     'disc', coalesce(l."الخصم فى البلد بالعملة الافتراضية", 0)) order by l.id), '[]')
                    from r l where trim(l."الفاتورة") = pick.no and trim(coalesce(l."مجموعة الصنف", '')) <> 'قطع غيار')) order by pick.d desc) from pick), '[]'))
      into res;
    if jsonb_array_length(res->'invoices') = 0 then
      return jsonb_build_object('ok', false, 'error', case when exists (select 1 from erp.invoices where "رقم الحساب"::text = a and "التاريخ" >= current_date - 365 and "المبلغ بالعملة الافتراضية" > 0)
                                                        then 'الفاتورة مش موجودة' else 'مفيش فواتير للتاجر ده' end);
    end if;
    return res;
  end if;

  with r as (
    select * from erp.invoices where "رقم الحساب"::text = a and "التاريخ" >= current_date - 365 and "الفاتورة" is not null and "المبلغ بالعملة الافتراضية" > 0
  ), g as (
    select trim("الفاتورة"::text) inv, max("التاريخ")::text date, round(sum("المبلغ بالعملة الافتراضية"), 2) total,
           jsonb_agg(jsonb_build_object('code', coalesce("رقم الصنف"::text, ''), 'name', coalesce("اسم الصنف", ''), 'qty', coalesce("الكمية", 0),
                     'amount', round(coalesce("المبلغ بالعملة الافتراضية", 0), 2)) order by id) lines
      from r group by 1
  )
  select jsonb_build_object('ok', true, 'acct', a,
    'name', coalesce((select "الأسم" from r order by "التاريخ" desc limit 1), ''),
    'lastDate', coalesce((select max(date) from g), ''),
    'total12m', coalesce((select round(sum(total), 2) from g), 0),
    'invoices', coalesce((select jsonb_agg(jsonb_build_object('inv', inv, 'date', date, 'total', total, 'lines', lines) order by date desc)
                            from (select * from g order by date desc limit 30) z), '[]'))
    into res;
  return res;
end $$;

revoke all on function public.field_reports(jsonb) from public;
revoke all on function public.field_invoices(jsonb) from public;
grant execute on function public.field_reports(jsonb) to anon, authenticated;
grant execute on function public.field_invoices(jsonb) to anon, authenticated;
