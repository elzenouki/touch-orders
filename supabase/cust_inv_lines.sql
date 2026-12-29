-- 🧾 سداد الفواتير: أصناف فواتير العميل، ومين فيها نازل بعرض
-- العرض = خصم إضافي 3% أو أكتر فوق خصم العميل الطبيعي (مركّب: 5% فوق 9.75% = 14.26%):
--   الخصم الفعلي = صافي القطعة (بالضريبة) بالنسبة لسعر القايمة وقتها، فبيمسك الخصم المكتوب والسعر المخفّض
--   سعر القايمة = أكتر سعر اتباع بيه الصنف لباقي عملاء المجموعة (45 يوم قبل / بعد، الأقل فيهم عشان الزيادات، وإلا 120 يوم)
--   الخصم الطبيعي = أعلى خصم متكرر في 15% على الأقل من فواتير العميل (وفاتورتين على الأقل)، وإلا الأكثر تكرارًا
create or replace function public.cust_inv_lines2(auth jsonb, acct text)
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
    select m.*, lst.lp, (case when m.v > 0 and lst.lp > 0 then 1 - m.np / lst.lp when m.x + m.v > 0 then m.x / (m.x + m.v) else 0 end) * 100 e from mine m left join lsx lst using (c, g, d)
  ), lvl as (
    select round(e) b, percentile_cont(0.5) within group (order by e)::numeric e, count(distinct f) n from ed where v > 0 and fit and e > -1 group by 1
  ), nat as (
    select greatest(0, coalesce((select max(e) from lvl where n >= 2 and n >= 0.15 * (select count(distinct f) from ed where v > 0)), (select e from lvl order by n desc, e desc limit 1), 0)) z
  ), r as (
    select ed.*, nat.z, case when ed.fit and ed.v > 0 and ed.e - nat.z >= 2 and (1 - (100 - ed.e) / nullif(100 - nat.z, 0)) * 100 >= 3 then round((1 - (100 - ed.e) / (100 - nat.z)) * 100, 1) end o from ed cross join nat
  )
  select coalesce(jsonb_object_agg(f, ls), '{}') into res from (
    select f, jsonb_agg(jsonb_build_object('c', c, 'n', n, 'q', q, 'p', round(p * kf, 2), 'x', case when x > 0 and x + v > 0 then round(x / (x + v) * 100, 2) else 0 end,
      'v', round(v * kf, 2), 'np', round(np, 2), 'o', o, 'z', case when o is not null then round(z, 2) end, 'm', case when o is not null then lp end) order by v desc, c) ls from r group by f) t;
  return jsonb_build_object('ok', true, 'result', res);
end $function$;
revoke all on function public.cust_inv_lines2(jsonb, text) from public;
grant execute on function public.cust_inv_lines2(jsonb, text) to anon, authenticated;
