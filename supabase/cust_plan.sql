-- 📅 العملاء ومواعيد الزيارة (للمشرفين): كل عملاء المندوب بآخر فاتورة وآخر زيارة والرصيد، وحفظ يوم الزيارة أو إيقاف العميل.
-- العميل المتوقف = visit_days 'مغلق' (نفس الكلمة المستخدمة قبل كده). كل حفظ بياخد نسخة في route_plan_backup، والتراجع من route_plan('undo').
create or replace function public.cust_plan(auth jsonb, act text, args jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare
  u    jsonb := auth_user(auth);
  a    jsonb := coalesce(args, '{}'::jsonb);
  rp   text := nullif(btrim(coalesce(a->>'rep', '')), '');
  it   jsonb := coalesce(a->'items', '[]'::jsonb);
  res  jsonb;
  n    int := 0;
begin
  if not coalesce((u->>'isAdmin')::boolean, false) then return jsonb_build_object('ok', false, 'error', 'الشاشة دي للمشرفين بس'); end if;
  if rp is null then return jsonb_build_object('ok', false, 'error', 'اختار المندوب'); end if;
  if not in_scope(scope_of(u), rp) then return jsonb_build_object('ok', false, 'error', 'المندوب ده مش تبعك'); end if;

  if act = 'list' then
    with c as materialized (select x.*, btrim(x.code) k1, nullif(btrim(x.system_code), '') k2 from customers x where x.rep = rp),
    s as materialized (
      select k, max(d) d from (
        select btrim("حساب الفاتورة") k, max("التاريخ")::date d from erp.sales_journal where "مبلغ الفاتورة" > 0 group by 1
        union all select btrim("حساب الفواتير"), max("التاريخ")::date from erp.invoices where "الكمية" > 0 group by 1
        union all select btrim("حساب العميل"), max("التاريخ")::date from erp.sales_journal_2025 where "مبلغ الفاتورة" > 0 group by 1) z group by 1),
    b as materialized (select btrim("حساب العميل") k, sum("رصيد الإقفال") v from erp.customer_balances group by 1)
    select coalesce(jsonb_agg(jsonb_build_object('code', c.code, 'name', norm(c.name), 'phone', coalesce(c.phone, ''), 'address', coalesce(c.address, ''),
             'area', coalesce(c.area, ''), 'notes', coalesce(c.notes, ''), 'day', coalesce(btrim(c.visit_days), ''),
             'visit', c.last_visit, 'order', c.last_order, 'added', c.added_on,
             'sale', (select max(s.d) from s where s.k in (c.k1, c.k2)),
             'bal', (select round(sum(b.v)) from b where b.k in (c.k1, c.k2))) order by norm(c.name)), '[]') into res from c;
    return jsonb_build_object('ok', true, 'result', jsonb_build_object('rows', res, 'today', biz_today(),
      'backup', (select jsonb_build_object('at', bk.at, 'by', bk.by, 'n', jsonb_array_length(bk.data)) from route_plan_backup bk where bk.rep = rp order by bk.id desc limit 1)));

  elsif act = 'save' then
    if jsonb_typeof(it) <> 'array' or jsonb_array_length(it) = 0 then return jsonb_build_object('ok', false, 'error', 'مفيش تغييرات'); end if;
    if exists (select 1 from jsonb_array_elements(it) x where coalesce(x->>'day', '?') not in ('الاحد', 'الاثنين', 'الثلاثاء', 'الاربعاء', 'الخميس', 'الجمعة', 'السبت', 'مغلق', '')) then
      return jsonb_build_object('ok', false, 'error', 'يوم غير معروف');
    end if;
    if exists (select 1 from jsonb_array_elements(it) x where not exists (select 1 from customers c where c.code = x->>'code' and c.rep = rp)) then
      return jsonb_build_object('ok', false, 'error', 'فيه عميل اتنقل من المندوب ده — حدّث الشاشة وجرّب تاني');
    end if;
    insert into route_plan_backup (by, rep, data)
    select u->>'name', rp, jsonb_agg(jsonb_build_object('code', c.code, 'visit_days', c.visit_days))
      from customers c where c.rep = rp and c.code in (select x->>'code' from jsonb_array_elements(it) x);
    update customers c set visit_days = x->>'day' from jsonb_array_elements(it) x where c.code = x->>'code' and c.rep = rp;
    get diagnostics n = row_count;
    return jsonb_build_object('ok', true, 'result', n);
  end if;
  return jsonb_build_object('ok', false, 'error', 'طلب غير معروف');
end $function$;
revoke all on function public.cust_plan(jsonb, text, jsonb) from public;
grant execute on function public.cust_plan(jsonb, text, jsonb) to anon, authenticated;
