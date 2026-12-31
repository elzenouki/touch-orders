-- 💼 حافظتين مفتوحين لنفس المندوب + نقل التحصيلات والمصروفات بينهم
-- box = رقم الحافظة المفتوحة (1 أو 2)، فاضي = 1. النسخ القديمة من التطبيق مابتبعتش رقم: بتشوف وبتقفل المفتوح كله زي الأول.
alter table public.payments add column if not exists box smallint default 1;
alter table public.expenses add column if not exists box smallint default 1;

drop function if exists public.wallet_json(text, wallets);
create or replace function public.wallet_json(rp text, w wallets, bx int default null)
returns jsonb language plpgsql stable as $function$
declare
  st date := wallet_start();
  pays jsonb; exps jsonb; t jsonb; bs jsonb;
begin
  with p as (
    select * from payments
    where case when w.id is null then wallet_id is null and same_rep(rep, rp) and day >= st and (bx is null or coalesce(box, 1) = bx) else wallet_id = w.id end),
  e as (
    select * from expenses
    where case when w.id is null then wallet_id is null and same_rep(rep, rp) and day >= st and (bx is null or coalesce(box, 1) = bx) else wallet_id = w.id end)
  select
    (select coalesce(jsonb_agg(pay_obj(p) || jsonb_build_object('kind', pay_kind(p.method)) order by p.day, p.at, p.seq), '[]') from p),
    (select coalesce(jsonb_agg(expense_obj(e) order by e.day, e.at, e.seq), '[]') from e),
    (select jsonb_build_object(
       'cash', mny((select sum(amount) from p where pay_kind(method) = 'cash')),
       'cheques', mny((select sum(amount) from p where pay_kind(method) = 'cheque')),
       'transfers', mny((select sum(amount) from p where pay_kind(method) = 'transfer')),
       'collected', mny((select sum(amount) from p)),
       'expenses', mny((select sum(amount) from e)),
       'tips', mny((select sum(amount) from e where kind = 'إكرامية')),
       'netCash', mny(coalesce((select sum(amount) from p where pay_kind(method) = 'cash'), 0) - coalesce((select sum(amount) from e), 0)),
       'from', dmy(least((select min(day) from p), (select min(day) from e))),
       'to', dmy(greatest((select max(day) from p), (select max(day) from e))),
       'payCount', (select count(*) from p)::int, 'expCount', (select count(*) from e)::int))
  into pays, exps, t;
  if w.id is null then  -- ملخص الحافظتين المفتوحين
    select jsonb_agg(jsonb_build_object('box', b, 'collected', mny((select sum(amount) from payments where wallet_id is null and same_rep(rep, rp) and day >= st and coalesce(box, 1) = b)),
        'n', (select count(*) from payments where wallet_id is null and same_rep(rep, rp) and day >= st and coalesce(box, 1) = b)::int + (select count(*) from expenses where wallet_id is null and same_rep(rep, rp) and day >= st and coalesce(box, 1) = b)::int) order by b)
      into bs from generate_series(1, 2) b;
  end if;
  return jsonb_build_object(
    'open', w.id is null, 'id', w.id, 'serial', w.serial, 'rep', coalesce(norm(w.rep), rp),
    'closedAt', case when w.id is null then '' else to_char(w.closed_at at time zone c_tz(), 'DD/MM/YYYY HH24:MI') end,
    'closedBy', coalesce(w.closed_by, ''),
    'from', case when w.id is null then t->>'from' else dmy(w.from_day) end,
    'to', case when w.id is null then t->>'to' else dmy(w.to_day) end,
    'payments', pays, 'expenses', exps, 'totals', t, 'box', bx, 'boxes', bs);
end $function$;

create or replace function public.wallet_box(p text) returns int language plpgsql stable as $function$
begin
  if norm(p) = '' then return null; end if;
  if norm(p) not in ('1', '2') then perform rej('رقم الحافظة غلط'); end if;
  return norm(p)::int;
end $function$;

drop function if exists public.f_get_wallet(jsonb, text, text);
create or replace function public.f_get_wallet(a jsonb, p_rep text, p_wallet text, p_box text default '')
returns jsonb language plpgsql as $function$
declare
  u jsonb := auth_user(a);
  wid bigint := nullif(tnum(p_wallet), 0)::bigint;
  w wallets;
  rp text;
begin
  if wid is not null then
    select * into w from wallets where id = wid;
    if not found or not in_scope(scope_of(u), w.rep) then perform rej('الحافظة دي مش موجودة'); end if;
    return wallet_json(w.rep, w);
  end if;
  rp := wallet_rep(u, p_rep);
  return wallet_json(rp, null::wallets, wallet_box(p_box));
end $function$;

drop function if exists public.f_close_wallet(jsonb, text);
create or replace function public.f_close_wallet(a jsonb, p_rep text, p_box text default '')
returns jsonb language plpgsql as $function$
declare
  u jsonb := auth_user(a);
  rp text := wallet_rep(u, p_rep);
  bx int := wallet_box(p_box);
  j jsonb; t jsonb; w wallets; n int;
begin
  perform pg_advisory_xact_lock(hashtext('wallets'));
  j := wallet_json(rp, null::wallets, bx);
  t := j->'totals';
  if (t->>'payCount')::int = 0 and (t->>'expCount')::int = 0 then perform rej('الحافظة فاضية — مفيش تحصيل ولا مصروفات من آخر تقفيل'); end if;
  select greatest(coalesce(max(serial), 0) + 1, coalesce(tnum(setting('أول رقم حافظة'))::int, 1)) into n from wallets;
  insert into wallets (serial, rep, from_day, to_day, closed_at, closed_by, cash, cheques, transfers, expenses, net_cash)
  values (n, rp, parse_day(j->>'from'), parse_day(j->>'to'), app_now(), u->>'name',
          (t->>'cash')::numeric, (t->>'cheques')::numeric, (t->>'transfers')::numeric, (t->>'expenses')::numeric, (t->>'netCash')::numeric)
  returning * into w;
  update payments set wallet_id = w.id
    where wallet_id is null and same_rep(rep, rp) and day >= wallet_start()
      and id in (select x->>'paymentId' from jsonb_array_elements(j->'payments') x);
  update expenses set wallet_id = w.id
    where wallet_id is null and id in (select x->>'id' from jsonb_array_elements(j->'expenses') x);
  return wallet_json(rp, w);
end $function$;

-- نقل تحصيلات / مصروفات لحافظة مفتوحة تانية (p = {rep, to, pays:[], exps:[]})
create or replace function public.f_move_wallet(a jsonb, p jsonb)
returns jsonb language plpgsql as $function$
declare
  u jsonb := auth_user(a);
  rp text := wallet_rep(u, p->>'rep');
  bx int := wallet_box(p->>'to');
  want int := jsonb_array_length(coalesce(p->'pays', '[]')) + jsonb_array_length(coalesce(p->'exps', '[]'));
  n int; k int;
begin
  if bx is null then perform rej('اختار الحافظة اللي هتنقل لها'); end if;
  if want = 0 then perform rej('اختار اللي هتنقله الأول'); end if;
  perform pg_advisory_xact_lock(hashtext('wallets'));
  update payments set box = bx where wallet_id is null and same_rep(rep, rp) and day >= wallet_start() and id in (select jsonb_array_elements_text(coalesce(p->'pays', '[]')));
  get diagnostics n = row_count;
  update expenses set box = bx where wallet_id is null and same_rep(rep, rp) and day >= wallet_start() and id in (select jsonb_array_elements_text(coalesce(p->'exps', '[]')));
  get diagnostics k = row_count;
  if n + k <> want then perform rej('فيه حاجة من اللي اخترتها اتقفلت أو اتمسحت — حدّث الحافظة وجرّب تاني'); end if;
  return jsonb_build_object('ok', true, 'moved', n + k);
end $function$;

-- المصروف بيتسجّل في الحافظة المفتوحة قدام المندوب، والمسار بتاع api_core
do $m$ declare s text; l int; begin
  s := pg_get_functiondef('public.f_add_expense(jsonb,jsonb,text)'::regprocedure);
  if s not like '%wallet_box%' then
    l := length(s);
    s := replace(s, 'notes, request_id, created_by)', 'notes, request_id, created_by, box)');
    s := replace(s, $x$nt, req, u->>'name')$x$, $x$nt, req, u->>'name', coalesce(wallet_box(p->>'box'), 1))$x$);
    if s not like '%created_by, box)%' or s not like '%wallet_box(p->>''box'')%' then raise exception 'f_add_expense changed'; end if;
    execute s;
  end if;
  s := pg_get_functiondef('public.api_core(text,jsonb)'::regprocedure);
  if s not like '%moveWallet%' then
    s := replace(s, 'f_get_wallet(g->0, g->>1, g->>2)', 'f_get_wallet(g->0, g->>1, g->>2, g->>3)');
    s := replace(s, 'f_close_wallet(g->0, g->>1)', E'f_close_wallet(g->0, g->>1, g->>2)\n    when ''moveWallet''          then f_move_wallet(g->0, g->1)');
    if s not like '%g->>2, g->>3)%moveWallet%' or s not like '%f_close_wallet(g->0, g->>1, g->>2)%' then raise exception 'api_core changed'; end if;
    execute s;
  end if;
end $m$;
revoke all on function public.wallet_json(text, wallets, int), public.wallet_box(text), public.f_get_wallet(jsonb, text, text, text), public.f_close_wallet(jsonb, text, text), public.f_move_wallet(jsonb, jsonb) from public, anon, authenticated;
