-- 🧾 سداد الفواتير: أصناف فواتير العميل، ومين فيها نازل بعرض
-- العرض = خصم إضافي 3% أو أكتر فوق خصم العميل الطبيعي (مركّب: 5% فوق 9.75% = 14.26%):
--   الخصم الفعلي = الأكبر من الخصم المكتوب وصافي القطعة (بالضريبة) بالنسبة لسعر القايمة وقتها، فبيمسك الخصم المكتوب والسعر المخفّض
--   سعر القايمة = أكتر سعر اتباع بيه الصنف لباقي عملاء المجموعة (45 يوم قبل / بعد، الأقل فيهم عشان الزيادات، وإلا 120 يوم)
--   الخصم الطبيعي = الأعلى من المتكرر في الشهور اللي من غير حملات (أبريل ومايو 2026) والمتكرر في الحملات ناقص خطوة 5%
--   (5% كمان على كل العملاء في الحملات: 0 ← 5، و5 ← 9.75، و9.75 ← 14.26، و14 ← 18.3)
create or replace function public.cust_inv_lines3(auth jsonb, acct text)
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
    select distinct l0.a, l0.c, l0.g, l0.d, round(l0.p * fx.kf) gp from l0 join fx using (f) where l0.q > 0 and l0.v > 0 and l0.p > 0 and fx.fit and l0.a <> k and l0.c in (select c from mine)
  ), key as (
    select distinct c, g, d from mine
  ), pr as materialized (
    select key.c, key.g, key.d, peer.gp, count(distinct peer.a) filter (where peer.d <= key.d and peer.d >= key.d - 45) nb, count(distinct peer.a) filter (where peer.d >= key.d and peer.d <= key.d + 45) nf, count(distinct peer.a) nn
      from key join peer on peer.c = key.c and peer.g = key.g and peer.d between key.d - 120 and key.d + 120 group by 1, 2, 3, 4
  ), lst as materialized (
    select c, g, d, coalesce(least((array_agg(gp order by nb desc, gp desc) filter (where nb >= 2))[1], (array_agg(gp order by nf desc, gp desc) filter (where nf >= 2))[1]), (array_agg(gp order by nn desc, gp desc))[1]) lp, bool_or(nb >= 2) nb0 from pr group by 1, 2, 3
  ), ownp as (  -- سعر الصنف المتكرر عند العميل نفسه (3 فواتير): بديل لو مفيش بيع لغيره قبلها، عشان سعر ما قبل الزيادة ما يتحسبش عرض
    select c, g, d, (array_agg(gp order by n desc, gp desc))[1] op from (select key.c, key.g, key.d, round(m.p * m.kf) gp, count(distinct m.f) n from key join mine m on m.c = key.c and m.g = key.g and m.p > 0 and m.d between key.d - 45 and key.d + 45 group by 1, 2, 3, 4 having count(distinct m.f) >= 3) z group by 1, 2, 3
  ), lsx as materialized (
    select lst.c, lst.g, lst.d, case when lst.nb0 then lst.lp else least(lst.lp, ownp.op) end lp from lst left join ownp using (c, g, d)
  ), ed as materialized (
    select m.*, lst.lp, greatest(case when m.v > 0 and lst.lp > 0 then 1 - m.np / lst.lp end, case when m.x > 0 and m.x + m.v > 0 then m.x / (m.x + m.v) end, case when lst.lp is null then 0 end) * 100 e, case when m.x > 0 and m.x + m.v > 0 then m.x / (m.x + m.v) * 100 end w from mine m left join lsx lst using (c, g, d)
  ), mon as materialized (  -- شهور من غير حملة: أقل من ربع أسطر الجملة (5% / 9.75%) على 9.75%
    select date_trunc('month', d) mo, count(*) filter (where x / (x + v) > 0.09) < 0.25 * count(*) lean
      from l0 where g ~ 'جمل' and q > 0 and v > 0 and x > 0 and (round(x / (x + v) * 100, 1) = 5 or round(x / (x + v) * 100, 1) between 9.7 and 9.8) group by 1
  ), lvl as (
    select coalesce(mon.lean, false) lean, ed.g ~ 'جمل' w, round(coalesce(ed.w, ed.e)) b, percentile_cont(0.5) within group (order by coalesce(ed.w, ed.e))::numeric e, count(distinct ed.f) n
      from ed left join mon on mon.mo = date_trunc('month', ed.d) where ed.v > 0 and ed.fit and coalesce(ed.w, ed.e) > -1 group by 1, 2, 3
  ), nat as (  -- الأعلى من: المتكرر في الشهور اللي من غير حملة، والمتكرر في الحملات ناقص خطوة 5% (وغير الجملة: المتكرر)
    select round(greatest(0, (select e from lvl where lean and w order by n desc, e limit 1),
      (select case when w and e >= 4.5 then 100 - (100 - e) / 0.95 else e end from lvl where not (lean and w) order by n desc, e limit 1)), 2) z0
  ), nt as (
    select case when z0 < 2 then 0 else z0 end z from nat
  ), r as (
    select ed.*, nt.z, case when ed.fit and ed.v > 0 and ed.e - nt.z >= 2 and (1 - (100 - ed.e) / nullif(100 - nt.z, 0)) * 100 >= 3 then round((1 - (100 - ed.e) / (100 - nt.z)) * 100, 1) end o from ed cross join nt
  )
  select coalesce(jsonb_object_agg(f, ls), '{}') || jsonb_build_object('_z', (select z from nt)) into res from (
    select f, jsonb_agg(jsonb_build_object('c', c, 'n', n, 'q', q, 'p', round(p * kf, 2), 'x', case when x > 0 and x + v > 0 then round(x / (x + v) * 100, 2) else 0 end,
      'v', round(v * kf, 2), 'np', round(np, 2), 'o', o, 'z', case when o is not null then z end, 'm', case when o is not null then lp end) order by v desc, c) ls from r group by f) t;
  return jsonb_build_object('ok', true, 'result', res);
end $function$;
revoke all on function public.cust_inv_lines3(jsonb, text) from public;
grant execute on function public.cust_inv_lines3(jsonb, text) to anon, authenticated;
