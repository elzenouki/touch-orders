-- 🧾 سداد الفواتير: أصناف فواتير العميل، ومين فيها نازل بسعر عرض
-- العرض محسوب: صافي سعر القطعة (بالضريبة) أقل 10% أو أكتر من وسيط باقي عملاء نفس المجموعة (30 يوم، أو 120 لو العملا قليلين)،
-- وأقل من خصم العميل المعتاد. الفواتير اللي أصنافها مش مطابقة لإجماليها مش بتتحسب
create or replace function public.cust_inv_lines(auth jsonb, acct text)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
#variable_conflict use_column
declare
  u   jsonb := auth_user(auth);
  k   text := btrim(coalesce(acct, ''));
  rp  text;
  res jsonb;
begin
  if not coalesce((u->>'isAdmin')::boolean, false) then return jsonb_build_object('ok', false, 'error', 'الشاشة دي للمشرفين بس'); end if;
  if k = '' then return jsonb_build_object('ok', false, 'error', 'اختار العميل'); end if;
  select erp.app_rep(r.rep) into rp from erp.v_acct_rep r where r.a = k;
  if rp is null then select c.rep into rp from customers c where btrim(c.code) = k or btrim(c.system_code) = k order by (btrim(c.code) = k) desc, c.id limit 1; end if;
  if not in_scope(scope_of(u), rp) then return jsonb_build_object('ok', false, 'error', 'العميل ده مش تبع مناديبك'); end if;

  with l0 as materialized (
    select "الفاتورة" f, btrim("رقم الحساب") a, "التاريخ"::date d, btrim("رقم الصنف") c, "اسم الصنف" n, "مجموعة العملاء" g, "الكمية"::numeric q,
           "سعر الوحدة"::numeric p, coalesce("الخصم فى البلد بالعملة الافتراضية"::numeric, 0) x, "المبلغ بالعملة الافتراضية"::numeric v
      from erp.invoices
  ), jt as materialized (
    select "الفاتورة" f, sum("مبلغ الفاتورة"::numeric) v from erp.sales_journal group by 1
  ), fx as materialized (  -- فواتير أسعارها من غير ضريبة: المعامل من إجمالي اليومية
    select i.f, case when jt.v / nullif(i.v, 0) between 1.135 and 1.145 then jt.v / i.v else 1 end kf, coalesce(jt.v / nullif(i.v, 0) between 1.135 and 1.145 or abs(jt.v - i.v) <= 2, false) fit from (select f, sum(v) v from l0 group by 1) i left join jt using (f)
  ), mine as materialized (
    select l0.*, fx.kf, fx.fit, l0.v * fx.kf / nullif(l0.q, 0) np from l0 join fx using (f) where l0.a = k and l0.q > 0
  ), peer as materialized (
    select l0.a, l0.c, l0.g, l0.d, l0.v * fx.kf / l0.q np from l0 join fx using (f) where l0.q > 0 and l0.v > 0 and fx.fit and l0.a <> k and l0.c in (select c from mine)
  ), key as (
    select distinct c, g, d from mine
  ), near as materialized (  -- سعر كل عميل تاني: أقرب فاتورة ليه من يوم الفاتورة دي
    select distinct on (key.c, key.g, key.d, peer.a) key.c, key.g, key.d, peer.np, abs(peer.d - key.d) <= 30 nr
      from key join peer on peer.c = key.c and peer.g = key.g and peer.d between key.d - 120 and key.d + 120 order by key.c, key.g, key.d, peer.a, abs(peer.d - key.d), peer.np desc
  ), med as materialized (  -- قريب (30 يوم) لو فيه 3 عملاء، وإلا 120 يوم
    select c, g, d, case when count(*) filter (where nr) >= 3 then percentile_cont(0.5) within group (order by np) filter (where nr) else percentile_cont(0.5) within group (order by np) end::numeric med, count(*) na
      from near group by 1, 2, 3
  ), own as (  -- مستوى خصم العميل المعتاد: خصمه الثابت مش عرض
    select percentile_cont(0.5) within group (order by m.np / med.med)::numeric ur from mine m join med using (c, g, d) where m.v > 0 and med.na >= 2 and med.med > 0
  ), r as (
    select m.*, med.med, case when m.fit and m.v > 0 and med.na >= 2 and m.np <= med.med * 0.9 and m.np <= med.med * own.ur * 0.93 then round((1 - m.np / med.med) * 100) end o
      from mine m left join med using (c, g, d) cross join own
  )
  select coalesce(jsonb_object_agg(f, ls), '{}') into res from (
    select f, jsonb_agg(jsonb_build_object('c', c, 'n', n, 'q', q, 'p', round(p * kf, 2), 'x', case when x > 0 and x + v > 0 then round(x / (x + v) * 100, 2) else 0 end,
      'v', round(v * kf, 2), 'np', round(np, 2), 'o', o, 'm', case when o is not null then round(med, 2) end) order by v desc, c) ls from r group by f) t;
  return jsonb_build_object('ok', true, 'result', res);
end $function$;
revoke all on function public.cust_inv_lines(jsonb, text) from public;
grant execute on function public.cust_inv_lines(jsonb, text) to anon, authenticated;
