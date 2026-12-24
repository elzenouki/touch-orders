-- دفتر العملاء: كل مندوب بيسجّل حسابات عملاه بإيده. المدير بيتفرج بس.
-- للمتابعة فقط: مابيأثرش على الطلبيات ولا التحصيل ولا حسابات الشركة.
create table public.rep_book_accounts (
  id bigint generated always as identity primary key,
  rep_id bigint not null, -- من غير قيد عشان مسح/ترجيع مندوب من الإدارة يفضل شغال
  customer_code text not null default '',
  name text not null,
  phone text not null default '',
  opening numeric not null default 0,
  note text not null default '',
  req text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);
create unique index rep_book_accounts_cust on public.rep_book_accounts (rep_id, customer_code) where customer_code <> '' and deleted_at is null;
create unique index rep_book_accounts_req on public.rep_book_accounts (rep_id, req) where req is not null;
create table public.rep_book_entries (
  id bigint generated always as identity primary key,
  account_id bigint not null references public.rep_book_accounts(id) on delete restrict,
  day date not null,
  descr text not null default '',
  debit numeric not null default 0 check (debit >= 0),
  credit numeric not null default 0 check (credit >= 0),
  req text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  check ((debit > 0) <> (credit > 0))
);
create index rep_book_entries_acc on public.rep_book_entries (account_id, day, id);
create unique index rep_book_entries_req on public.rep_book_entries (account_id, req) where req is not null;
alter table public.rep_book_accounts enable row level security;
alter table public.rep_book_entries enable row level security;
revoke all on public.rep_book_accounts, public.rep_book_entries from public, anon, authenticated;

-- المندوب صاحب الدفتر (للكتابة) — المدير والمخزن مرفوضين
create function public.book_owner_(u jsonb) returns bigint language plpgsql stable as $f$
declare r reps;
begin
  if coalesce((u->>'isAdmin')::boolean, false) then perform rej('المدير بيتفرج على الدفاتر بس'); end if;
  select * into r from reps where lower(norm(email)) = u->>'email' limit 1;
  if r.id is null or coalesce(r.role, '') = 'warehouse' then perform rej('الدفتر للمناديب بس'); end if;
  return r.id;
end $f$;

-- حساب واحد يقدر اليوزر ده يشوفه (صاحبه، أو مدير في نطاقه)
create function public.book_acc_(u jsonb, p_id text) returns public.rep_book_accounts language plpgsql stable as $f$
declare b rep_book_accounts; r reps;
begin
  if coalesce(p_id, '') !~ '^\d{1,18}$' then perform rej('الحساب مش موجود'); end if;
  select * into b from rep_book_accounts where id = p_id::bigint;
  if b.id is not null then select * into r from reps where id = b.rep_id; end if;
  if b.id is null or not coalesce(lower(norm(r.email)) = u->>'email'
       or ((u->>'isAdmin')::boolean and in_scope(scope_of(u), r.name)), false) then
    perform rej('الحساب مش موجود');
  end if;
  return b;
end $f$;

create function public.f_book_list(a jsonb, p_rep text) returns jsonb language plpgsql as $f$
declare u jsonb := auth_user(a); adm boolean := coalesce((u->>'isAdmin')::boolean, false); rid bigint; rname text;
begin
  if adm and norm(p_rep) = '' then
    return jsonb_build_object('mode', 'reps', 'rows', (
      select coalesce(jsonb_agg(jsonb_build_object('rep', nm, 'n', n, 'due', due::float8, 'owed', owed::float8, 'last', last::text) order by due desc, nm), '[]')
        from (select norm(r.name) nm, count(x.id) n, coalesce(sum(greatest(x.bal, 0)), 0) due, coalesce(sum(greatest(-x.bal, 0)), 0) owed, max(x.last) last
                from reps r left join (
                  select b.id, b.rep_id, b.opening + coalesce(sum(e.debit - e.credit), 0) bal, max(e.day) last
                    from rep_book_accounts b left join rep_book_entries e on e.account_id = b.id and e.deleted_at is null
                   where b.deleted_at is null group by b.id) x on x.rep_id = r.id
               where not coalesce(r.is_admin, false) and coalesce(r.role, '') <> 'warehouse' and in_scope(scope_of(u), r.name)
               group by r.id, r.name) y));
  end if;
  if adm then
    select id, norm(name) into rid, rname from reps where same_rep(name, p_rep) and in_scope(scope_of(u), name) limit 1;
    if rid is null then perform rej('المندوب مش موجود'); end if;
  else
    rid := book_owner_(u); rname := u->>'name';
  end if;
  return jsonb_build_object('mode', 'accs', 'rep', rname, 'canEdit', not adm, 'rows', (
    select coalesce(jsonb_agg(jsonb_build_object('id', id, 'code', customer_code, 'name', name, 'phone', phone, 'bal', bal::float8, 'n', n, 'last', last::text, 'del', del) order by name), '[]')
      from (select b.id, b.customer_code, b.name, b.phone, b.deleted_at is not null del,
                   b.opening + coalesce(sum(e.debit - e.credit), 0) bal, count(e.id) n, max(e.day) last
              from rep_book_accounts b left join rep_book_entries e on e.account_id = b.id and e.deleted_at is null
             where b.rep_id = rid and (b.deleted_at is null or not adm) group by b.id) x));
end $f$;

create function public.f_book_acc(a jsonb, p_id text) returns jsonb language plpgsql as $f$
declare u jsonb := auth_user(a); b rep_book_accounts := book_acc_(u, p_id); r reps; co numeric; up timestamptz;
begin
  select * into r from reps where id = b.rep_id;
  if b.customer_code <> '' then
    -- رصيد الشركة: بس لو العميل لسه على خط المندوب ده
    select sum(cb."رصيد الإقفال"), max(cb.updated_at) into co, up from erp.customer_balances cb
     where btrim(cb."حساب العميل") in (select btrim(x) from customers c, unnest(array[c.code, c.system_code]) x
            where c.code = b.customer_code and same_rep(c.rep, r.name) and coalesce(btrim(x), '') <> '');
  end if;
  return jsonb_build_object('id', b.id, 'code', b.customer_code, 'name', b.name, 'phone', b.phone, 'opening', b.opening::float8, 'note', b.note,
    'rep', norm(r.name), 'canEdit', not coalesce((u->>'isAdmin')::boolean, false), 'del', b.deleted_at is not null,
    'company', co::float8, 'companyAt', up,
    'rows', (select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'day', e.day::text, 'descr', e.descr, 'd', e.debit::float8, 'c', e.credit::float8, 'del', e.deleted_at is not null) order by e.day, e.id), '[]')
               from rep_book_entries e where e.account_id = b.id and (e.deleted_at is null or not coalesce((u->>'isAdmin')::boolean, false))));
end $f$;

create function public.f_book_acc_save(a jsonb, it jsonb) returns jsonb language plpgsql as $f$
declare
  u jsonb := auth_user(a); rid bigint := book_owner_(u); b rep_book_accounts; c customers;
  v_name text := left(norm(it->>'name'), 120); v_code text := norm(it->>'code'); v_req text := nullif(left(norm(it->>'req'), 80), '');
  v_open numeric := case when norm(it->>'opening') = '' then 0 else tnum(it->>'opening') end;
begin
  if v_name = '' then perform rej('اكتب اسم العميل'); end if;
  if v_open is null or abs(v_open) > 100000000 then perform rej('الرصيد الافتتاحي غلط'); end if;
  if norm(it->>'id') <> '' then
    b := book_acc_(u, it->>'id');
    if b.deleted_at is not null then perform rej('الحساب ده ممسوح — رجّعه الأول'); end if;
    update rep_book_accounts set name = v_name, phone = left(norm(it->>'phone'), 40), opening = round(v_open, 2), note = left(norm(it->>'note'), 300), updated_at = now() where id = b.id;
    return jsonb_build_object('id', b.id);
  end if;
  if v_req is not null then
    select * into b from rep_book_accounts where rep_id = rid and req = v_req;
    if b.id is not null then return jsonb_build_object('id', b.id); end if;
  end if;
  if v_code <> '' then
    c := find_customer(v_code);
    if c.id is null or not (norm(c.rep) = '' or same_rep(c.rep, u->>'name')) then perform rej('العميل ده مش من عملاك'); end if;
    v_code := c.code;
    select * into b from rep_book_accounts where rep_id = rid and customer_code = v_code and deleted_at is null;
    if b.id is not null then perform rej('العميل ده موجود في دفترك فعلًا'); end if;
  end if;
  insert into rep_book_accounts (rep_id, customer_code, name, phone, opening, note, req)
  values (rid, v_code, v_name, left(norm(it->>'phone'), 40), round(v_open, 2), left(norm(it->>'note'), 300), v_req) returning * into b;
  return jsonb_build_object('id', b.id);
end $f$;

create function public.f_book_entry_save(a jsonb, it jsonb) returns jsonb language plpgsql as $f$
declare
  u jsonb := auth_user(a); rid bigint := book_owner_(u); b rep_book_accounts; e rep_book_entries;
  amt numeric := round(tnum(it->>'amount'), 2); d date := coalesce(parse_day(it->>'day'), biz_today());
  k text := it->>'dir'; v_req text := nullif(left(norm(it->>'req'), 80), ''); ds text := left(norm(it->>'descr'), 200);
begin
  b := book_acc_(u, it->>'acc');
  if b.deleted_at is not null then perform rej('الحساب ده ممسوح — رجّعه الأول'); end if;
  if coalesce(k, '') not in ('d', 'c') then perform rej('اختار عليه ولا له'); end if;
  if amt is null or amt <= 0 then perform rej('اكتب المبلغ'); end if;
  if amt > 100000000 then perform rej('المبلغ كبير قوي — راجعه'); end if;
  if d > biz_today() + 1 then perform rej('التاريخ ده لسه ماجاش'); end if;
  if d < date '2015-01-01' then perform rej('التاريخ غلط'); end if;
  if norm(it->>'id') <> '' then
    if norm(it->>'id') !~ '^\d{1,18}$' then perform rej('الحركة مش موجودة'); end if;
    update rep_book_entries set day = d, descr = ds, debit = case when k = 'd' then amt else 0 end, credit = case when k = 'c' then amt else 0 end, updated_at = now()
     where id = norm(it->>'id')::bigint and account_id = b.id and deleted_at is null returning * into e;
    if e.id is null then perform rej('الحركة مش موجودة'); end if;
    return jsonb_build_object('id', e.id);
  end if;
  if v_req is not null then
    select * into e from rep_book_entries where account_id = b.id and req = v_req;
    if e.id is not null then return jsonb_build_object('id', e.id); end if;
  end if;
  insert into rep_book_entries (account_id, day, descr, debit, credit, req)
  values (b.id, d, ds, case when k = 'd' then amt else 0 end, case when k = 'c' then amt else 0 end, v_req) returning * into e;
  return jsonb_build_object('id', e.id);
end $f$;

-- مسح/ترجيع (المسح بيخبّي بس، مفيش حاجة بتضيع)
create function public.f_book_del(a jsonb, p_what text, p_id text, p_undo text) returns jsonb language plpgsql as $f$
declare u jsonb := auth_user(a); rid bigint := book_owner_(u); b rep_book_accounts; ac bigint; un boolean := coalesce(p_undo, '') in ('1', 'true');
begin
  if coalesce(p_id, '') !~ '^\d{1,18}$' then perform rej('مش موجود'); end if;
  if p_what = 'acc' then
    b := book_acc_(u, p_id);
    if un and b.customer_code <> '' and exists (select 1 from rep_book_accounts where rep_id = rid and customer_code = b.customer_code and deleted_at is null and id <> b.id) then
      perform rej('العميل ده ليه حساب تاني شغال في دفترك');
    end if;
    update rep_book_accounts set deleted_at = case when un then null else now() end, updated_at = now() where id = b.id;
  elsif p_what = 'entry' then
    select account_id into ac from rep_book_entries where id = p_id::bigint;
    b := book_acc_(u, ac::text);
    update rep_book_entries set deleted_at = case when un then null else now() end, updated_at = now() where id = p_id::bigint;
  else perform rej('طلب غلط'); end if;
  return jsonb_build_object('done', true);
end $f$;

revoke execute on function public.book_owner_(jsonb), public.book_acc_(jsonb, text), public.f_book_list(jsonb, text), public.f_book_acc(jsonb, text),
  public.f_book_acc_save(jsonb, jsonb), public.f_book_entry_save(jsonb, jsonb), public.f_book_del(jsonb, text, text, text) from public, anon, authenticated;

do $do$
declare s text; o text := '    else null end;';
begin
  select pg_get_functiondef('public.api_core(text,jsonb)'::regprocedure) into s;
  if strpos(s, 'getBook''') > 0 then return; end if;
  if (length(s) - length(replace(s, o, ''))) / length(o) <> 1 then raise exception 'api_core: anchor'; end if;
  execute replace(s, o, $x$    when 'getBook'             then f_book_list(g->0, g->>1)
    when 'getBookAcc'          then f_book_acc(g->0, g->>1)
    when 'saveBookAcc'         then f_book_acc_save(g->0, g->1)
    when 'saveBookEntry'       then f_book_entry_save(g->0, g->1)
    when 'delBook'             then f_book_del(g->0, g->>1, g->>2, g->>3)
$x$ || o);
end $do$;
