-- الدفتر التلقائي: الدفعات من التطبيق + المبيعات والمرتجعات من يومية الشركة بتنزل لوحدها (بتتحسب لحظتها، مفيش نسخ).
-- أوامر منفصلة (getBookAuto / getBookAccAuto / linkBookAcc) — الدفتر اليدوي (getBook / getBookAcc) زي ما هو.
create table public.rep_book_cfg (
  id int primary key default 1 check (id = 1),
  start_day date not null, taken_at timestamptz not null default now());
create table public.rep_book_start ( -- رصيد الشركة أول اليوم ده لكل رقم حساب
  acct text primary key, balance numeric not null);
create table public.rep_book_pend ( -- دفعات قبل البداية ولسه ما نزلتش في رصيد الشركة وقتها
  payment_id text primary key);
alter table public.rep_book_cfg enable row level security;
alter table public.rep_book_start enable row level security;
alter table public.rep_book_pend enable row level security;
revoke all on public.rep_book_cfg, public.rep_book_start, public.rep_book_pend from public, anon, authenticated;

create index if not exists invoices_bill_acct_idx on erp.invoices (btrim("حساب الفواتير"));

-- رقم الحساب في الشركة ← كود العميل اللي الحركة تنزل عنده. فرع مالوش رصيد لوحده وفواتيره على حساب رئيسي: كله ينزل على الرئيسي.
create function public.book_keys_() returns table (k text, code text) language sql stable as $f$
  with ba as materialized (select distinct btrim("حساب العميل") a from erp.customer_balances),
  c as materialized (select x.id, x.code, btrim(x.code) k1, nullif(btrim(x.system_code), '') k2 from customers x),
  m as materialized (
    select c.id, c.k1, c.k2, coalesce(
      case when not exists (select 1 from ba where ba.a = c.k1) then coalesce(
        (select t.code from c t where t.k1 = c.k2 and t.id <> c.id limit 1),
        (select t.code from (select (array_agg(btrim(i."رقم الحساب") order by i."التاريخ" desc, i.id desc))[1] a from erp.invoices i where btrim(i."حساب الفواتير") = c.k1 and btrim(i."رقم الحساب") <> c.k1) z join c t on t.k1 = z.a limit 1)) end,
      c.code) code from c)
  select distinct on (x.k) x.k, x.code from (
    select m.k1 k, m.code, 0 p, m.id from m
    union all select m.k2, m.code, 1, m.id from m) x
   where coalesce(x.k, '') <> '' order by x.k, x.p, x.id
$f$;

-- دفعات التطبيق اللي لسه ما ظهرتش في سيستم الشركة (نفس العميل والمبلغ، وكل حركة في الشركة بتقفل دفعة واحدة)
create function public.book_unposted_(p_from date, p_to date, p_before date, p_code text default null) returns setof text language plpgsql stable as $f$
declare p record; hit text; used text[] := '{}';
begin
  for p in with bk as materialized (select * from book_keys_()) select y.id, y.day, y.amount, y.method, y.code, array(select z.k from bk z where z.code = y.code) ks
             from (select x.id, x.day, x.amount, x.method, k.code from payments x join bk k on k.k = btrim(x.customer_code)
                    where x.day between p_from and p_to and x.amount > 0 and (p_code is null or k.code = p_code)) y order by y.day, y.id loop
    hit := null;
    if p.method <> 'شيك' then
      select c.unique_key into hit from erp.cash_collections c
       where btrim(c."كود العميل") = any(p.ks) and abs(c."مبلغ العملة") = p.amount and c."تاريخ التحصيل" between p.day - 3 and p.day + 15
         and (p_before is null or c."تاريخ التحصيل" < p_before) and c.unique_key <> all(used)
       order by c."تاريخ التحصيل", c.unique_key limit 1;
      if hit is not null then used := used || hit; end if;
    end if;
    if hit is null and p.method in ('شيك', 'تحويل بنكي') and (
         exists (select 1 from erp.cheques c where btrim(c."كود العميل") = any(p.ks) and abs(c."مبلغ العملة") = p.amount)
         or exists (select 1 from erp.cheque_collections c where btrim(c."حساب العميل") = any(p.ks) and abs(c."مبلغ العملة") = p.amount and c."تاريخ التحصيل" >= p.day - 3)) then
      hit := 'x';
    end if;
    if hit is null then return next p.id; end if;
  end loop;
end $f$;

-- تحديد/إعادة تحديد يوم البداية: رصيد الشركة الحالي ناقص أي حركة بتاريخ اليوم ده أو بعده. يتشغّل بعد يوم البداية بقليل.
create function public.book_start_(p_day date) returns json language plpgsql as $f$
declare n int; q int;
begin
  delete from rep_book_start where true; delete from rep_book_pend where true;
  insert into rep_book_start (acct, balance)
  select b.a, round(b.v - coalesce(j.v, 0) + coalesce(c.v, 0), 2)
    from (select btrim("حساب العميل") a, sum("رصيد الإقفال") v from erp.customer_balances where btrim("حساب العميل") <> '' group by 1) b
    left join (select btrim("حساب الفاتورة") a, sum("مبلغ الفاتورة") v from erp.sales_journal where "التاريخ" >= p_day group by 1) j on j.a = b.a
    left join (select btrim("كود العميل") a, sum("مبلغ العملة" - coalesce("مدين", 0)) v from erp.cash_collections where "تاريخ التحصيل" >= p_day group by 1) c on c.a = b.a
   where b.v is not null;
  get diagnostics n = row_count;
  insert into rep_book_pend select book_unposted_(p_day - 14, p_day - 1, p_day);
  get diagnostics q = row_count;
  insert into rep_book_cfg (id, start_day, taken_at) values (1, p_day, now()) on conflict (id) do update set start_day = excluded.start_day, taken_at = now();
  return json_build_object('accounts', n, 'pending', q);
end $f$;

-- كل الحركات التلقائية من يوم البداية (لعميل واحد أو للكل)
create function public.book_moves_(p_code text default null) returns table (code text, day date, kind text, ref text, d numeric, c numeric, descr text) language sql stable as $f$
  with keys as materialized (select * from book_keys_() z where p_code is null or z.code = p_code), cfg as (select start_day s from rep_book_cfg)
  select k.code, j."التاريخ", case when j."مبلغ الفاتورة" > 0 then 'sale' when exists (select 1 from erp.invoices i where i."رقم الحساب" = j."حساب الفاتورة" and i."التاريخ" = j."التاريخ" and i."الفاتورة" = j."الفاتورة") then 'ret' else 'disc' end,
         j."الفاتورة", round(greatest(j."مبلغ الفاتورة", 0), 2), round(greatest(-j."مبلغ الفاتورة", 0), 2),
         -- فاتورة فرع على حساب رئيسي: اسم الفرع
         case when norm(j."الاسم") <> norm(n."الاسم") then regexp_replace(norm(j."الاسم"), '^.*(جملة ماركت|فتح الله للجملة)[ /-]*', '') else '' end
    from erp.sales_journal j join keys k on k.k = btrim(j."حساب الفاتورة") left join erp.customer_balances n on btrim(n."حساب العميل") = k.k cross join cfg
   where j."التاريخ" >= cfg.s and round(j."مبلغ الفاتورة", 2) <> 0
  union all
  select k.code, p.day, 'pay', p.id, 0, p.amount,
         'دفعة ' || coalesce(nullif(norm(p.method), ''), 'نقدي') || case when p.method = 'شيك' and p.cheque_date is not null then ' يستحق ' || to_char(p.cheque_date, 'DD/MM/YYYY') else '' end || coalesce((select ' – ' || regexp_replace(norm(pc.name), '^.*(جملة ماركت|فتح الله للجملة)[ /-]*', '') from customers pc where pc.code = btrim(p.customer_code) and pc.code <> k.code limit 1), '')
    from payments p join keys k on k.k = btrim(p.customer_code), cfg
   where p.amount > 0 and (p.day >= cfg.s or p.id in (select payment_id from rep_book_pend))
$f$;

-- حسابات الدفتر: عملا المندوب (تلقائي) + أي حساب كتبه بإيده
create function public.book_auto_accs_(p_rep bigint default null) returns table (rep_id bigint, id text, code text, name text, phone text, bal numeric, n bigint, last date, del boolean, auto boolean) language sql stable as $f$
  with cfg as (select start_day s from rep_book_cfg),
  cust as materialized (select c.code, norm(c.name) nm, norm(c.phone) ph, r.id rid from customers c join reps r on same_rep(c.rep, r.name)
            where norm(c.rep) <> '' and not coalesce(r.is_admin, false) and coalesce(r.role, '') <> 'warehouse' and (p_rep is null or r.id = p_rep)),
  st as (select k.code, sum(s.balance) v from rep_book_start s join book_keys_() k on k.k = s.acct group by 1),
  mv as (select m.code, sum(m.d - m.c) v, count(*) n, max(m.day) l from book_moves_() m group by 1),
  bk as (select b.*, (b.deleted_at is null and exists (select 1 from cust c where c.code = b.customer_code and c.rid = b.rep_id)) lnk from rep_book_accounts b where p_rep is null or b.rep_id = p_rep),
  en as (select b.id, sum(e.debit - e.credit) filter (where not b.lnk or st.v is null or e.day >= (select s from cfg)) v, count(*) n, max(e.day) l
           from bk b join rep_book_entries e on e.account_id = b.id and e.deleted_at is null left join st on st.code = b.customer_code group by b.id)
  select c.rid, 'c:' || c.code, c.code, coalesce(b.name, c.nm), coalesce(nullif(b.phone, ''), c.ph, ''), coalesce(st.v, b.opening, 0) + coalesce(mv.v, 0) + coalesce(en.v, 0),
         coalesce(mv.n, 0) + coalesce(en.n, 0), greatest(mv.l, en.l), false, true
    from cust c left join st on st.code = c.code left join mv on mv.code = c.code left join bk b on b.lnk and b.customer_code = c.code and b.rep_id = c.rid left join en on en.id = b.id
   where b.id is not null or mv.n > 0 or abs(coalesce(st.v, 0)) >= 1
  union all
  select b.rep_id, b.id::text, b.customer_code, b.name, b.phone, b.opening + coalesce(en.v, 0), coalesce(en.n, 0), en.l, b.deleted_at is not null, false
    from bk b left join en on en.id = b.id where not b.lnk
$f$;

create function public.f_book_auto_list(a jsonb, p_rep text) returns jsonb language plpgsql as $f$
declare u jsonb := auth_user(a); adm boolean := coalesce((u->>'isAdmin')::boolean, false); rid bigint; rname text; cf rep_book_cfg;
begin
  select * into cf from rep_book_cfg;
  if adm and norm(p_rep) = '' then
    return jsonb_build_object('mode', 'reps', 'start', cf.start_day::text, 'rows', (
      select coalesce(jsonb_agg(jsonb_build_object('rep', nm, 'n', n, 'due', due::float8, 'owed', owed::float8, 'last', last::text) order by due desc, nm), '[]')
        from (select norm(r.name) nm, count(x.id) n, coalesce(sum(greatest(x.bal, 0)), 0) due, coalesce(sum(greatest(-x.bal, 0)), 0) owed, max(x.last) last
                from reps r left join (select * from book_auto_accs_() where not del) x on x.rep_id = r.id
               where not coalesce(r.is_admin, false) and coalesce(r.role, '') <> 'warehouse' and in_scope(scope_of(u), r.name) group by r.id, r.name) y));
  end if;
  if adm then
    select id, norm(name) into rid, rname from reps where same_rep(name, p_rep) and in_scope(scope_of(u), name) limit 1;
    if rid is null then perform rej('المندوب مش موجود'); end if;
  else
    rid := book_owner_(u); rname := u->>'name';
  end if;
  return jsonb_build_object('mode', 'accs', 'rep', rname, 'canEdit', not adm, 'start', cf.start_day::text, 'rows', (
    select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'code', x.code, 'name', x.name, 'phone', x.phone, 'bal', x.bal::float8, 'n', x.n, 'last', x.last::text, 'del', x.del, 'auto', x.auto) order by x.name), '[]')
      from book_auto_accs_(rid) x where not x.del or not adm));
end $f$;

-- عميل التطبيق اللي اليوزر ده يقدر يشوف حسابه + المندوب بتاعه
create function public.book_cust_(u jsonb, p_code text, out c public.customers, out r public.reps) language plpgsql stable as $f$
begin
  select * into c from customers x where x.code = p_code limit 1;
  if c.id is not null and norm(c.rep) <> '' then
    select * into r from reps x where same_rep(x.name, c.rep) and not coalesce(x.is_admin, false) and coalesce(x.role, '') <> 'warehouse' limit 1;
  end if;
  if r.id is null or not coalesce(lower(norm(r.email)) = u->>'email' or ((u->>'isAdmin')::boolean and in_scope(scope_of(u), r.name)), false) then
    perform rej('الحساب مش موجود');
  end if;
end $f$;

create function public.f_book_auto_acc(a jsonb, p_id text) returns jsonb language plpgsql as $f$
declare
  u jsonb := auth_user(a); adm boolean := coalesce((u->>'isAdmin')::boolean, false); b rep_book_accounts; c customers; r reps; cf rep_book_cfg;
  st numeric; co numeric; up timestamptz; wt text[]; lnk boolean := false;
begin
  select * into cf from rep_book_cfg;
  if left(coalesce(p_id, ''), 2) = 'c:' then
    select (x.c).* into c from book_cust_(u, substr(p_id, 3)) x;
    select (x.r).* into r from book_cust_(u, substr(p_id, 3)) x;
    select * into b from rep_book_accounts x where x.rep_id = r.id and x.customer_code = c.code and x.deleted_at is null;
    lnk := true;
  else
    b := book_acc_(u, p_id);
    select * into r from reps where id = b.rep_id;
    if b.deleted_at is null and b.customer_code <> '' then
      select * into c from customers x where x.code = b.customer_code and same_rep(x.rep, r.name) limit 1;
      lnk := c.id is not null;
    end if;
  end if;
  if not lnk then return f_book_acc(a, p_id); end if;
  select sum(s.balance) into st from rep_book_start s join book_keys_() k on k.k = s.acct where k.code = c.code;
  select sum(cb."رصيد الإقفال"), max(cb.updated_at) into co, up from erp.customer_balances cb join book_keys_() k on k.k = btrim(cb."حساب العميل") where k.code = c.code;
  wt := array(select book_unposted_(greatest(cf.start_day - 14, biz_today() - 30), biz_today(), null, c.code));
  return jsonb_build_object('id', p_id, 'row', b.id, 'auto', true, 'code', c.code, 'name', coalesce(b.name, norm(c.name)), 'phone', coalesce(nullif(b.phone, ''), norm(c.phone), ''),
    'start', cf.start_day::text, 'openLock', st is not null, 'opening', coalesce(st, b.opening, 0)::float8, 'ownOpening', coalesce(b.opening, 0)::float8, 'note', coalesce(b.note, ''),
    'rep', norm(r.name), 'canEdit', not adm, 'del', false, 'company', co::float8, 'companyAt', up,
    'rows', (select coalesce(jsonb_agg(x.j order by x.day, x.o, x.ref), '[]') from (
      select m.day, case m.kind when 'pay' then 2 else 1 end o, m.ref, jsonb_build_object('id', m.kind || ':' || m.ref, 'k', m.kind, 'ref', m.ref, 'day', m.day::text, 'd', m.d::float8, 'c', m.c::float8, 'del', false,
          'descr', case m.kind when 'sale' then 'فاتورة بيع' when 'ret' then 'مرتجع' when 'disc' then 'خصم / تسوية' else m.descr end || case when m.kind <> 'pay' and m.descr <> '' then ' – ' || m.descr else '' end,
          'wait', m.kind = 'pay' and m.ref = any(wt),
          'items', case when m.kind in ('sale', 'ret') then (select jsonb_agg(jsonb_build_array(i."اسم الصنف", abs(i."الكمية")::float8, abs(i."المبلغ بالعملة الافتراضية")::float8) order by i.id) from erp.invoices i
             where btrim(i."رقم الحساب") in (select k.k from book_keys_() k where k.code = c.code) and i."التاريخ" = m.day and i."الفاتورة" = m.ref) end) j
        from book_moves_(c.code) m
      union all
      select e.day, 3, lpad(e.id::text, 18, '0'), jsonb_build_object('id', e.id, 'day', e.day::text, 'descr', e.descr, 'd', e.debit::float8, 'c', e.credit::float8, 'del', e.deleted_at is not null,
          'pre', st is not null and e.day < cf.start_day)
        from rep_book_entries e where e.account_id = b.id and (e.deleted_at is null or not adm)) x));
end $f$;

-- حساب تلقائي هيتكتب فيه بالإيد لأول مرة: يتفتحله سطر في الدفتر
create function public.f_book_link(a jsonb, p_code text) returns jsonb language plpgsql as $f$
declare u jsonb := auth_user(a); rid bigint := book_owner_(u); c customers; v bigint;
begin
  select (x.c).* into c from book_cust_(u, p_code) x;
  insert into rep_book_accounts (rep_id, customer_code, name, phone) values (rid, c.code, left(norm(c.name), 120), left(norm(c.phone), 40))
    on conflict (rep_id, customer_code) where customer_code <> '' and deleted_at is null do nothing;
  select id into v from rep_book_accounts where rep_id = rid and customer_code = c.code and deleted_at is null;
  return jsonb_build_object('id', v);
end $f$;

revoke execute on function public.book_keys_(), public.book_unposted_(date, date, date, text), public.book_start_(date), public.book_moves_(text), public.book_auto_accs_(bigint),
  public.f_book_auto_list(jsonb, text), public.book_cust_(jsonb, text), public.f_book_auto_acc(jsonb, text), public.f_book_link(jsonb, text) from public, anon, authenticated;

do $do$
declare s text; o text := '    else null end;';
begin
  select pg_get_functiondef('public.api_core(text,jsonb)'::regprocedure) into s;
  if strpos(s, 'getBookAuto''') > 0 then return; end if;
  if (length(s) - length(replace(s, o, ''))) / length(o) <> 1 then raise exception 'api_core: anchor'; end if;
  execute replace(s, o, $x$    when 'getBookAuto'         then f_book_auto_list(g->0, g->>1)
    when 'getBookAccAuto'      then f_book_auto_acc(g->0, g->>1)
    when 'linkBookAcc'         then f_book_link(g->0, g->>1)
$x$ || o);
end $do$;

select public.book_start_(date '2026-12-25'); -- بداية تجريبية للبيتا (آخر حركة في ملف الشركة 24/12). الرسمي: 1/1/2027
