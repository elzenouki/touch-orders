-- 💵 تحصيلات العملاء (للمشرفين، قراءة بس): النقدي والشيكات المحصّلة من سيستم الشركة لكل عميل.
-- لازم تفضل volatile: auth_user بتمسح من auth_fail، ولو stable الـ API بيشغّلها read-only وتقع.
-- list: مجموع كل عميل في الفترة، ومقسّم بالشهر (m) • rows: كل الدفعات في الفترة (لعميل واحد لو acct موجود، أو للكل عشان الإكسل).
-- «رد دفعة» بينزل في ملف الشركة بمبلغ موجب وقيمته في عمود «مدين»، فبيتحسب هنا بالسالب.
-- نفس أقسام «مبيعات العملاء» (جملة وخاص)، واللي مالوش قسم بيظهر بس لو متسجل عميل في التطبيق.
create or replace function public.cust_coll(auth jsonb, act text, args jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
#variable_conflict use_column
declare
  u    jsonb := auth_user(auth);
  sc   text[];
  a    jsonb := coalesce(args, '{}'::jsonb);
  k    text := btrim(coalesce(a->>'acct', ''));
  d1   date;
  d2   date;
  res  jsonb;
begin
  if not coalesce((u->>'isAdmin')::boolean, false) then return jsonb_build_object('ok', false, 'error', 'الشاشة دي للمشرفين بس'); end if;
  if act not in ('list', 'rows') then return jsonb_build_object('ok', false, 'error', 'طلب غير معروف'); end if;
  if coalesce(a->>'from', '') !~ '^\d{4}-\d{2}-\d{2}$' or coalesce(a->>'to', '') !~ '^\d{4}-\d{2}-\d{2}$' then return jsonb_build_object('ok', false, 'error', 'اختار الفترة'); end if;
  d1 := (a->>'from')::date; d2 := (a->>'to')::date;
  if d2 < d1 then return jsonb_build_object('ok', false, 'error', 'تاريخ البداية بعد النهاية'); end if;
  sc := scope_of(u);

  with ev as materialized (
    select btrim(c."كود العميل") a, btrim(c."اسم العميل") nm, c."تاريخ التحصيل"::date d, 'cash' t,
           (case when coalesce(c."مدين", 0) > 0 then -c."مدين" else c."مبلغ العملة" end)::numeric v, coalesce(btrim(c."النص"), '') note, null::text rep, null::date due
      from erp.cash_collections c
     where c."نوع الدفع" = 'نقدي' and c."تاريخ التحصيل" between d1 and d2 and (k = '' or btrim(c."كود العميل") = k)
    union all
    select btrim(q."حساب العميل"), btrim(q."الأسم"), q."تاريخ التحصيل"::date, 'cheque', q."مبلغ العملة"::numeric, coalesce(btrim(q."رقم الشيك"::text), ''), btrim(q."شريحة"), q."تاريخ الأستحقاق"::date
      from erp.cheque_collections q
     where q."تاريخ التحصيل" between d1 and d2 and (k = '' or btrim(q."حساب العميل") = k)
  ), ac as (
    select a, max(nm) nm, max(nullif(rep, '')) qrep from ev group by a
  ), vs as materialized (select a, sec from erp.v_acct_sec
  ), vr as materialized (select a, rep from erp.v_acct_rep
  ), cu as materialized (
    select distinct on (z.k) z.k, z.rep from (select btrim(code) k, rep, 0 p, id from customers union all select btrim(system_code), rep, 1, id from customers where coalesce(btrim(system_code), '') <> '') z order by z.k, z.p, z.id
  ), i as materialized (
    select ac.a, ac.nm, s.sec, erp.app_rep(coalesce(nullif(r.rep, ''), ac.qrep, c.rep)) rep
      from ac left join vs s on s.a = ac.a left join vr r on r.a = ac.a left join cu c on c.k = ac.a
     where s.sec in ('جملة', 'خاص') or (s.sec is null and c.rep is not null)
  ), ok as (
    select * from i where not erp.is_wh(coalesce(rep, '')) and in_scope(sc, rep)
  ), mm as materialized (
    select a, jsonb_object_agg(ym, v) m from (select a, to_char(d, 'YYYY-MM') ym, round(sum(v)) v from ev group by 1, 2) z group by a
  )
  select case when act = 'list' then
      (select coalesce(jsonb_agg(x.j order by x.v desc), '[]') from (
         select sum(ev.v) v, jsonb_build_object('c', ok.a, 'n', ok.nm, 'r', coalesce(ok.rep, ''), 's', coalesce(ok.sec, 'أخرى'),
                  'cash', round(coalesce(sum(ev.v) filter (where t = 'cash'), 0)), 'chq', round(coalesce(sum(ev.v) filter (where t = 'cheque'), 0)),
                  'k', count(*) filter (where ev.v > 0), 'back', round(-coalesce(sum(ev.v) filter (where ev.v < 0), 0)), 'last', max(d) filter (where ev.v > 0),
                  'm', mm.m) j
           from ev join ok on ok.a = ev.a join mm on mm.a = ok.a group by ok.a, ok.nm, ok.rep, ok.sec, mm.m) x)
    else
      (select coalesce(jsonb_agg(jsonb_build_object('c', ok.a, 'n', ok.nm, 'r', coalesce(ok.rep, ''), 's', coalesce(ok.sec, 'أخرى'), 'd', ev.d, 't', ev.t, 'v', round(ev.v, 2), 'x', ev.note, 'due', ev.due) order by ev.d desc, ok.a), '[]')
         from ev join ok on ok.a = ev.a)
    end into res;
  return jsonb_build_object('ok', true, 'result', jsonb_build_object('rows', res, 'today', biz_today(),
    'first', (select min("تاريخ التحصيل") from erp.cash_collections), 'last', (select max("تاريخ التحصيل") from erp.cash_collections)));
end $function$;
revoke all on function public.cust_coll(jsonb, text, jsonb) from public;
grant execute on function public.cust_coll(jsonb, text, jsonb) to anon, authenticated;
