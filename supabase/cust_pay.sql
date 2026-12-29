-- 🧾 سداد فواتير العميل (للمشرفين، بتعرض بس): كل فاتورة اتسدّدت إمتى، بقاعدة «الأقدم يتسدّد الأول».
-- ملفات الشركة مش بتربط الدفعة بالفاتورة، فالحساب بيبدأ من رصيد العميل الحالي ويرجع لورا عشان يطلع رصيد أول المدة (imp).
-- الشيك بينزل من رصيد الشركة يوم استلامه، بس تاريخ السداد هنا يوم تحصيله؛ واللي لسه ما اتحصّلش بيغطي الفاتورة بتاريخ استحقاقه (st = cheque).
-- لازم تفضل volatile: auth_user بتمسح من auth_fail.
create or replace function public.cust_pay(auth jsonb, acct text)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
#variable_conflict use_column
declare
  u    jsonb := auth_user(auth);
  k    text := btrim(coalesce(acct, ''));
  rp   text;
  nm   text;
  cl   numeric;
  up   timestamptz;
  asof date;
  res  jsonb;
begin
  if not coalesce((u->>'isAdmin')::boolean, false) then return jsonb_build_object('ok', false, 'error', 'الشاشة دي للمشرفين بس'); end if;
  if k = '' then return jsonb_build_object('ok', false, 'error', 'اختار العميل'); end if;
  select erp.app_rep(r.rep) into rp from erp.v_acct_rep r where r.a = k;
  if rp is null then select c.rep into rp from customers c where btrim(c.code) = k or btrim(c.system_code) = k order by (btrim(c.code) = k) desc, c.id limit 1; end if;
  if not in_scope(scope_of(u), rp) then return jsonb_build_object('ok', false, 'error', 'العميل ده مش تبع مناديبك'); end if;
  select sum(b."رصيد الإقفال"), max(b.updated_at), max(btrim(b."الاسم")) into cl, up, nm from erp.customer_balances b where btrim(b."حساب العميل") = k;
  if cl is null then return jsonb_build_object('ok', false, 'error', 'العميل ده مالوش رصيد في ملف الأرصدة، فمش هنقدر نحسب سداد فواتيره'); end if;
  asof := (up at time zone 'Africa/Cairo')::date;

  with j as materialized (
    select s."الفاتورة" f, s."التاريخ"::date d, sum(s."مبلغ الفاتورة")::numeric v from erp.sales_journal s where btrim(s."حساب الفاتورة") = k group by 1, 2
  ), cr as materialized (
    select d, -v v, false pend, d <= asof ded from j where v < 0
    union all
    select c."تاريخ التحصيل"::date, (case when coalesce(c."مدين", 0) > 0 then -c."مدين" else c."مبلغ العملة" end)::numeric, false, c."تاريخ التحصيل" <= asof from erp.cash_collections c where btrim(c."كود العميل") = k
    union all
    select q."تاريخ التحصيل"::date, q."مبلغ العملة"::numeric, false, true from erp.cheque_collections q where btrim(q."حساب العميل") = k and q."تاريخ التحصيل" is not null
    union all
    select h."تاريخ الاستحقاق"::date, h."مبلغ العملة"::numeric, true, not (h."الحالة" = 'CustomerCheqReceive' and h."تاريخ آخر حركة"::date > asof) from erp.cheques h where btrim(h."كود العميل") = k
  ), t as (
    select cl - coalesce((select sum(v) from j where v > 0 and d <= asof), 0) + coalesce((select sum(v) from cr where ded), 0) imp,
           coalesce((select sum(v) from cr), 0) tot,
           cl + coalesce((select sum(v) from j where v > 0 and d > asof), 0) - coalesce((select sum(v) from cr where not ded), 0) bal,
           coalesce((select sum(v) from cr where pend), 0) pend
  ), pc as materialized (
    select pend, d, sum(sum(v)) over (order by pend, d) c from cr group by pend, d
  ), iv as (
    select null::text f, null::date d, t.imp v, t.imp c from t where t.imp > 1
    union all
    select j.f, j.d, j.v, t.imp + sum(j.v) over (order by j.d, j.f) from j cross join t where j.v > 0
  ), r as (
    select iv.*, (select min(pc.d) from pc where not pc.pend and pc.c >= iv.c - 1) paid, (select min(pc.d) from pc where pc.pend and pc.c >= iv.c - 1) due,
           least(iv.v, greatest(0, iv.c - t.tot)) rem
      from iv cross join t
  )
  select jsonb_build_object('acct', k, 'name', nm, 'rep', coalesce(rp, ''), 'asof', asof, 'today', biz_today(), 'bal', round(t.bal, 2), 'pend', round(t.pend, 2),
    'rows', (select coalesce(jsonb_agg(jsonb_build_object('f', f, 'd', d, 'v', round(v, 2),
         'st', case when rem > 1 then case when rem < v - 1 then 'part' else 'open' end when paid is null then 'cheque' else 'paid' end,
         'p', case when rem > 1 then null when paid is null then due else greatest(paid, coalesce(d, paid)) end,
         'rem', case when rem > 1 then round(rem, 2) else 0 end) order by d desc nulls last, f desc), '[]') from r))
    into res from t;
  return jsonb_build_object('ok', true, 'result', res);
end $function$;
revoke all on function public.cust_pay(jsonb, text) from public;
grant execute on function public.cust_pay(jsonb, text) to anon, authenticated;
