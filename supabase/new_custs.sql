-- 🌱 عملاء جداد لسه ما اشتغلوش (للمشرفين): اتسجلوا من التطبيق (كودهم بيبدأ بـ N) ومالهمش كود شركة.
-- code_check: بيعرض اسم الحساب في الشركة قبل الربط • code_set: بيحط كود الشركة، وساعتها العميل بيخرج من القايمة.
create or replace function public.new_custs(auth jsonb, act text, args jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare
  u    jsonb := auth_user(auth);
  sc   text[];
  a    jsonb := coalesce(args, '{}'::jsonb);
  k    text := btrim(coalesce(a->>'acct', ''));
  c    customers;
  o    customers;
  nm   text;
  res  jsonb;
begin
  if not coalesce((u->>'isAdmin')::boolean, false) then return jsonb_build_object('ok', false, 'error', 'الشاشة دي للمشرفين بس'); end if;
  sc := scope_of(u);

  if act = 'list' then
    select coalesce(jsonb_agg(x.j order by x.added_on desc nulls last, x.id desc), '[]') into res from (
      select q.id, q.added_on, jsonb_build_object('code', q.code, 'name', norm(q.name), 'rep', coalesce(q.rep, ''), 'phone', coalesce(q.phone, ''), 'area', coalesce(q.area, ''),
        'address', coalesce(q.address, ''), 'notes', coalesce(q.notes, ''), 'added', q.added_on, 'lat', q.lat, 'lng', q.lng, 'stopped', coalesce(btrim(q.visit_days), '') = 'مغلق',
        'n', (select count(*) from visits v where v.customer_code = q.code),
        'visits', (select coalesce(jsonb_agg(jsonb_build_object('day', v.day, 'result', coalesce(v.result, ''), 'reason', coalesce(v.reason, ''), 'notes', coalesce(v.notes, '')) order by v.day desc, v.seq desc), '[]')
                     from (select * from visits v0 where v0.customer_code = q.code order by v0.day desc, v0.seq desc limit 5) v),
        'orders', (select count(distinct l.doc_id) from order_lines l where l.customer_code = q.code and coalesce(l.type, '') !~ 'مرتجع'),
        'paid', (select coalesce(sum(p.amount), 0)::float8 from payments p where p.customer_code = q.code),
        'same', (select coalesce(jsonb_agg(jsonb_build_object('code', s.code, 'acct', coalesce(nullif(btrim(s.system_code), ''), case when s.code ~ '^\d+$' then s.code end), 'name', norm(s.name), 'rep', coalesce(s.rep, ''))), '[]')
                   from customers s where s.id <> q.id and norm_ar_(s.name) = norm_ar_(q.name))) j
        from customers q where q.code ~ '^N' and coalesce(btrim(q.system_code), '') = '' and in_scope(sc, q.rep)) x;
    return jsonb_build_object('ok', true, 'result', jsonb_build_object('rows', res, 'today', biz_today()));

  elsif act in ('code_check', 'code_set') then
    select * into c from customers where code = a->>'code' and code ~ '^N';
    if c.id is null or not in_scope(sc, c.rep) then return jsonb_build_object('ok', false, 'error', 'العميل مش موجود'); end if;
    if k !~ '^\d{3,10}$' then return jsonb_build_object('ok', false, 'error', 'كود الشركة أرقام بس'); end if;
    select * into o from customers where id <> c.id and (btrim(code) = k or btrim(system_code) = k) order by (btrim(code) = k) desc limit 1;
    select max(norm("الاسم")) into nm from erp.customer_balances where btrim("حساب العميل") = k;
    if nm is null then select max(norm("الأسم")) into nm from erp.invoices where btrim("حساب الفواتير") = k; end if;
    if act = 'code_check' then
      return jsonb_build_object('ok', true, 'result', jsonb_build_object('acct', k, 'name', nm,
        'owner', case when o.id is not null then jsonb_build_object('code', o.code, 'name', norm(o.name), 'rep', coalesce(o.rep, '')) end));
    end if;
    if o.id is not null then return jsonb_build_object('ok', false, 'error', 'الكود ده متسجل على ' || norm(o.name)); end if;
    if coalesce(btrim(c.system_code), '') <> '' then return jsonb_build_object('ok', false, 'error', 'العميل ده ليه كود بالفعل: ' || c.system_code); end if;
    update customers set system_code = k where id = c.id;
    return jsonb_build_object('ok', true, 'result', true);
  end if;
  return jsonb_build_object('ok', false, 'error', 'طلب غير معروف');
end $function$;
revoke all on function public.new_custs(jsonb, text, jsonb) from public;
grant execute on function public.new_custs(jsonb, text, jsonb) to anon, authenticated;
