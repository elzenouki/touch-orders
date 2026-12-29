-- 🥇 عروض الذهب: شرايح ومدد سداد لكل عرض، ومين استحق
create table if not exists public.gold_offers (
  id bigint generated always as identity primary key,
  name text not null, d1 date not null, d2 date not null,
  days int not null default 45, ov_days int not null default 60, ov_gold boolean not null default false,
  tiers jsonb not null, rep boolean not null default true, active boolean not null default true,
  updated_at timestamptz not null default now(), updated_by text
);
alter table public.gold_offers enable row level security;
revoke all on public.gold_offers from anon, authenticated;

-- مدة سداد خاصة لعميل في عرض معيّن (بدل مدة العرض)
create table if not exists public.gold_extra (
  offer_id bigint not null references public.gold_offers(id), acct text not null,
  days int not null, ov_days int not null, note text not null default '',
  updated_at timestamptz not null default now(), updated_by text, primary key (offer_id, acct)
);
alter table public.gold_extra enable row level security;
revoke all on public.gold_extra from anon, authenticated;

-- أجزاء فواتير العرض (o = أفران / r = باقي الأصناف) والمدفوع منها في ميعاده
-- الدفع: الأقدم الأول، وجوه العرض اللي ميعاده أقرب. الشيك بتاريخ استحقاقه. مرتجع أصناف العرض بينقص من المبلغ ومش بيتحسب دفع
create or replace function erp.gold_calc(oid bigint, sc text[])
returns table (a text, nm text, rp text, f text, d date, pt text, v numeric, ret numeric, dl date, sure numeric, pend numeric, late numeric)
language sql stable security definer set search_path to 'public' as $function$
  with o as materialized (select * from public.gold_offers where id = oid),
  j0 as materialized (
    select s."الفاتورة" f, btrim(s."حساب الفاتورة") a, max(s."التاريخ"::date) d, sum(s."مبلغ الفاتورة")::numeric v, max(btrim(s."الاسم")) nm, bool_or(s."مجموعة العملاء" ~ 'جمل') w
      from erp.sales_journal s group by 1, 2
  ), ac as materialized (
    select j0.a, max(j0.nm) nm, max(coalesce(erp.app_rep(vr.rep), '')) rp from j0 cross join o left join erp.v_acct_rep vr on vr.a = j0.a
     where j0.w and j0.v > 0 and j0.d between o.d1 and o.d2 group by 1
  ), acc as materialized (select * from ac where in_scope(sc, ac.rp)),
  j as materialized (select j0.* from j0 join acc using (a)),
  ln as materialized (
    select i."الفاتورة" f, btrim(i."رقم الحساب") a, btrim(i."رقم الصنف") c, case when i."مجموعة الصنف" ~ 'فران' and i."اسم الصنف" !~ 'سخان' then 'o' else 'r' end pt, sum(i."المبلغ بالعملة الافتراضية"::numeric) v
      from erp.invoices i join acc on acc.a = btrim(i."رقم الحساب") group by 1, 2, 3, 4
  ), lt as materialized (select f, a, sum(v) v from ln group by 1, 2),
  l as materialized (  -- أسطر بقيمة اليومية (بالضريبة)
    select ln.f, ln.a, ln.c, ln.pt, j.d, j.v jv, ln.v * case when lt.v <> 0 and j.v / lt.v between 0.5 and 2.6 then j.v / lt.v else 1 end v from ln join lt using (f, a) join j using (f, a)
  ), ol as materialized (
    select l.* from l cross join o where l.jv > 0 and l.v > 0 and l.d between o.d1 and o.d2
  ), rl as materialized (
    select l.f, l.a, l.c, -l.v v, sum(-l.v) over (partition by l.a, l.c) t from l cross join o left join public.gold_extra e on e.offer_id = o.id and e.acct = l.a where l.jv < 0 and l.v < 0 and l.d between o.d1 and o.d2 + greatest(o.days, o.ov_days, e.days, e.ov_days)
  ), rd as materialized (  -- المرتجع بيتشال من آخر فاتورة فيها الصنف
    select ol.*, least(ol.v, greatest(0, coalesce(rt.t, 0) - coalesce(sum(ol.v) over (partition by ol.a, ol.c order by ol.d desc, ol.f desc rows between unbounded preceding and 1 preceding), 0))) red
      from ol left join (select distinct a, c, t from rl) rt using (a, c)
  ), mt as (  -- الجزء من كل مرتجع اللي اتشال من العرض
    select rl.f, rl.a, sum(rl.v * x.red / rl.t) m from rl join (select a, c, sum(red) red from rd group by 1, 2) x using (a, c) group by 1, 2
  ), pt as materialized (
    select a, f, d, pt, sum(v) v, sum(red) ret from rd group by 1, 2, 3, 4
    union all
    select j.a, j.f, j.d, 'r', j.v, 0 from j cross join o where j.v > 0 and j.d between o.d1 and o.d2 and not exists (select 1 from ol where ol.f = j.f and ol.a = j.a)
  ), bl as materialized (
    select btrim(b."حساب العميل") a, sum(b."رصيد الإقفال") cl, (max(b.updated_at) at time zone 'Africa/Cairo')::date asof from erp.customer_balances b join acc on acc.a = btrim(b."حساب العميل") group by 1
  ), cr as materialized (
    select j.a, j.d, -j.v - coalesce(mt.m, 0) v, -j.v gross, false pend, coalesce(j.d <= bl.asof, true) ded from j left join mt using (f, a) left join bl using (a) where j.v < 0
    union all
    select acc.a, c."تاريخ التحصيل"::date, x.v, x.v, false, coalesce(c."تاريخ التحصيل" <= bl.asof, true) from erp.cash_collections c join acc on acc.a = btrim(c."كود العميل") left join bl on bl.a = acc.a
      cross join lateral (select (case when coalesce(c."مدين", 0) > 0 then -c."مدين" else c."مبلغ العملة" end)::numeric v) x
    union all
    select acc.a, coalesce(q."تاريخ الأستحقاق", q."تاريخ التحصيل")::date, q."مبلغ العملة", q."مبلغ العملة", false, true from erp.cheque_collections q join acc on acc.a = btrim(q."حساب العميل") where q."تاريخ التحصيل" is not null
    union all
    select acc.a, h."تاريخ الاستحقاق"::date, h."مبلغ العملة", h."مبلغ العملة", true, not (h."الحالة" = 'CustomerCheqReceive' and h."تاريخ آخر حركة"::date > coalesce(bl.asof, h."تاريخ آخر حركة"::date)) from erp.cheques h join acc on acc.a = btrim(h."كود العميل") left join bl on bl.a = acc.a
  ), js as (select j.a, sum(j.v) filter (where j.d <= bl.asof) s, sum(j.v) filter (where j.d < o.d1) p from j cross join o left join bl using (a) where j.v > 0 group by 1
  ), cs as (select cr.a, sum(cr.gross) filter (where cr.ded) s from cr group by 1
  ), bs as materialized (  -- اللي عليه قبل العرض
    select acc.a, coalesce(bl.cl - coalesce(js.s, 0) + coalesce(cs.s, 0), 0) + coalesce(js.p, 0) b from acc left join bl using (a) left join js using (a) left join cs using (a)
  ), q as materialized (
    select pt.*, pt.v - pt.ret nv, pt.d + case pt.pt when 'o' then coalesce(e.ov_days, o.ov_days) else coalesce(e.days, o.days) end dl from pt cross join o left join public.gold_extra e on e.offer_id = o.id and e.acct = pt.a  -- مدة خاصة للعميل
  ), z as materialized (
    select q.*, bs.b + coalesce(sum(q.nv) over (partition by q.a order by q.dl, q.d, q.f, q.pt rows between unbounded preceding and 1 preceding), 0) b0 from q join bs using (a)
  ), g as (
    select z.a, z.f, z.d, z.pt, z.v, z.ret, z.dl, z.nv, z.b0, coalesce(sum(cr.v) filter (where not cr.pend and cr.d <= z.dl), 0) s0, coalesce(sum(cr.v) filter (where cr.d <= z.dl), 0) p0, coalesce(sum(cr.v) filter (where not cr.pend), 0) t0
      from z left join cr on cr.a = z.a group by 1, 2, 3, 4, 5, 6, 7, 8, 9
  ), s as (
    select g.*, least(nv, greatest(0, s0 - b0)) s, least(nv, greatest(0, p0 - b0)) p, least(nv, greatest(0, t0 - b0)) t from g
  )
  select s.a, acc.nm, acc.rp, s.f, s.d, s.pt, round(s.v, 2), round(s.ret, 2), s.dl, round(s.s, 2), round(greatest(0, s.p - s.s), 2), round(greatest(0, s.t - greatest(s.s, s.p)), 2) from s join acc using (a)
$function$;
revoke all on function erp.gold_calc(bigint, text[]) from public;

create or replace function public.gold_offer(auth jsonb, act text, args jsonb default '{}')
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare
  u   jsonb := auth_user(auth);
  sc  text[];
  i   bigint := nullif(args->>'id', '')::bigint;
  t   jsonb;
  res jsonb;
begin
  if not coalesce((u->>'isAdmin')::boolean, false) then return jsonb_build_object('ok', false, 'error', 'الشاشة دي للمشرفين بس'); end if;
  sc := scope_of(u);
  if act = 'list' then
    select jsonb_build_object('edit', sc is null, 'today', biz_today(), 'rows', coalesce(jsonb_agg(jsonb_build_object('id', g.id, 'name', g.name, 'd1', g.d1, 'd2', g.d2, 'days', g.days, 'ov', g.ov_days, 'ovg', g.ov_gold, 'tiers', g.tiers, 'rep', g.rep) order by g.d1 desc, g.id desc), '[]'))
      into res from gold_offers g where g.active;
    return jsonb_build_object('ok', true, 'result', res);
  elsif act = 'report' then
    if not exists (select 1 from gold_offers g where g.id = i and g.active) then return jsonb_build_object('ok', false, 'error', 'العرض ده مش موجود'); end if;
    select jsonb_build_object('today', biz_today(), 'rows', coalesce(jsonb_agg(x.j), '[]')) into res from (
      select jsonb_build_object('c', c.a, 'n', max(c.nm), 'r', max(c.rp), 'x', (select jsonb_build_object('days', e.days, 'ov', e.ov_days, 'note', e.note, 'by', e.updated_by) from gold_extra e where e.offer_id = i and e.acct = c.a), 'p', jsonb_agg(jsonb_build_object('f', c.f, 'd', c.d, 't', c.pt, 'v', c.v, 'ret', c.ret, 'dl', c.dl, 's', c.sure, 'p', c.pend, 'l', c.late) order by c.d desc, c.f desc, c.pt)) j
        from erp.gold_calc(i, sc) c group by c.a) x;
    return jsonb_build_object('ok', true, 'result', res);
  end if;
  if sc is not null then return jsonb_build_object('ok', false, 'error', 'تعديل العروض لصاحب الحساب بس'); end if;
  if act = 'del' then
    update gold_offers g set active = false, updated_at = now(), updated_by = u->>'name' where g.id = i;
    return jsonb_build_object('ok', true, 'result', true);
  elsif act = 'extra' then
    if btrim(coalesce(args->>'acct', '')) = '' or not exists (select 1 from gold_offers g where g.id = i and g.active) then return jsonb_build_object('ok', false, 'error', 'العرض ده مش موجود'); end if;
    if coalesce((args->>'clear')::boolean, false) then
      delete from gold_extra e where e.offer_id = i and e.acct = btrim(args->>'acct');
      return jsonb_build_object('ok', true, 'result', true);
    end if;
    if coalesce((args->>'days')::int, 0) not between 1 and 365 or coalesce((args->>'ov')::int, 0) not between 1 and 365 then return jsonb_build_object('ok', false, 'error', 'المدة لازم تكون من 1 لـ 365 يوم'); end if;
    insert into gold_extra (offer_id, acct, days, ov_days, note, updated_by) values (i, btrim(args->>'acct'), (args->>'days')::int, (args->>'ov')::int, left(btrim(coalesce(args->>'note', '')), 120), u->>'name')
      on conflict (offer_id, acct) do update set days = excluded.days, ov_days = excluded.ov_days, note = excluded.note, updated_at = now(), updated_by = excluded.updated_by;
    return jsonb_build_object('ok', true, 'result', true);
  elsif act = 'save' then
    if btrim(coalesce(args->>'name', '')) = '' then return jsonb_build_object('ok', false, 'error', 'اكتب اسم العرض'); end if;
    if (args->>'d1') is null or (args->>'d2') is null or (args->>'d2')::date < (args->>'d1')::date or (args->>'d2')::date - (args->>'d1')::date > 366 then return jsonb_build_object('ok', false, 'error', 'راجع تاريخ بداية ونهاية العرض'); end if;
    if coalesce((args->>'days')::int, 0) not between 1 and 365 or coalesce((args->>'ov')::int, 0) not between 1 and 365 then return jsonb_build_object('ok', false, 'error', 'المدة لازم تكون من 1 لـ 365 يوم'); end if;
    select jsonb_agg(jsonb_build_object('v', e.v, 'g', e.g) order by e.v desc) into t from (select distinct on (v) v, g from (select (x->>'v')::numeric v, left(btrim(x->>'g'), 40) g from jsonb_array_elements(coalesce(args->'tiers', '[]')) x) y where v > 0 and g <> '' order by v) e;
    if t is null then return jsonb_build_object('ok', false, 'error', 'اكتب شريحة واحدة على الأقل'); end if;
    if i is null then
      insert into gold_offers (name, d1, d2, days, ov_days, ov_gold, tiers, rep, updated_by)
        values (left(btrim(args->>'name'), 80), (args->>'d1')::date, (args->>'d2')::date, (args->>'days')::int, (args->>'ov')::int, coalesce((args->>'ovg')::boolean, false), t, coalesce((args->>'rep')::boolean, true), u->>'name') returning id into i;
    else
      update gold_offers g set name = left(btrim(args->>'name'), 80), d1 = (args->>'d1')::date, d2 = (args->>'d2')::date, days = (args->>'days')::int, ov_days = (args->>'ov')::int, ov_gold = coalesce((args->>'ovg')::boolean, false),
        tiers = t, rep = coalesce((args->>'rep')::boolean, true), updated_at = now(), updated_by = u->>'name' where g.id = i and g.active;
      if not found then return jsonb_build_object('ok', false, 'error', 'العرض ده مش موجود'); end if;
    end if;
    return jsonb_build_object('ok', true, 'result', i);
  end if;
  return jsonb_build_object('ok', false, 'error', 'طلب غير معروف');
end $function$;
revoke all on function public.gold_offer(jsonb, text, jsonb) from public;
grant execute on function public.gold_offer(jsonb, text, jsonb) to anon, authenticated;
