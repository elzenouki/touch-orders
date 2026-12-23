-- قائمة الأسعار المعتمدة (للعرض والإرسال للعملاء) — منفصلة عن items (أسعار الطلبيات)
create table if not exists public.price_list (
  id bigint generated always as identity primary key,
  cat text not null,
  code text not null default '',
  name text not null,
  carton int,
  price numeric not null default 0,
  sort int not null default 0,
  updated_at timestamptz not null default now()
);
create table if not exists public.price_list_meta (
  id int primary key default 1 check (id = 1),
  issued date not null default (now() at time zone 'Africa/Cairo')::date,
  hotline text not null default '15127',
  note text not null default 'الأسعار بالجنيه المصري وقابلة للتغيير دون إشعار مسبق. الكرتونة = عدد القطع في الكرتونة.',
  updated_by text,
  updated_at timestamptz not null default now()
);
alter table public.price_list enable row level security;
alter table public.price_list_meta enable row level security;
revoke all on public.price_list, public.price_list_meta from anon, authenticated;

create or replace function public.f_price_list(a jsonb) returns jsonb language plpgsql as $$
declare u jsonb := auth_user(a); m public.price_list_meta;
begin
  select * into m from public.price_list_meta where id = 1;
  return jsonb_build_object(
    'issued', to_char(coalesce(m.issued, current_date), 'DD-MM-YYYY'),
    'hotline', coalesce(m.hotline, ''), 'note', coalesce(m.note, ''),
    'canEdit', coalesce((u->>'isAdmin')::boolean, false),
    'rows', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'cat', cat, 'code', code, 'name', name, 'carton', carton, 'price', price::float8)
                     order by cs, sort, id), '[]')
             from (select p.*, min(sort) over (partition by cat) cs from public.price_list p) x));
end $$;

create or replace function public.f_price_touch_(who text) returns void language sql as $$
  insert into public.price_list_meta (id, issued, updated_by, updated_at) values (1, (now() at time zone 'Africa/Cairo')::date, who, now())
  on conflict (id) do update set issued = excluded.issued, updated_by = excluded.updated_by, updated_at = now();
$$;

create or replace function public.f_price_save(a jsonb, it jsonb) returns jsonb language plpgsql as $$
declare
  u jsonb := auth_user(a);
  v_id bigint := nullif(it->>'id', '')::bigint;
  v_cat text := nullif(btrim(coalesce(it->>'cat', '')), '');
  v_name text := nullif(btrim(coalesce(it->>'name', '')), '');
  v_code text := btrim(coalesce(it->>'code', ''));
  v_carton int := nullif(regexp_replace(coalesce(it->>'carton', ''), '[^0-9]', '', 'g'), '')::int;
  v_price numeric := nullif(regexp_replace(coalesce(it->>'price', ''), '[^0-9.]', '', 'g'), '')::numeric;
  v_sort int;
begin
  if not coalesce((u->>'isAdmin')::boolean, false) then raise exception 'ده للمدير بس'; end if;
  if v_cat is null then raise exception 'اكتب القسم'; end if;
  if v_name is null then raise exception 'اكتب اسم الصنف'; end if;
  if v_price is null or v_price < 0 then raise exception 'السعر غلط'; end if;
  if v_id is null then
    select coalesce(max(sort), (select coalesce(max(sort), 0) + 1000 from public.price_list)) + 1 into v_sort from public.price_list where cat = v_cat;
    insert into public.price_list (cat, code, name, carton, price, sort) values (v_cat, v_code, v_name, v_carton, v_price, v_sort) returning id into v_id;
  else
    update public.price_list set cat = v_cat, code = v_code, name = v_name, carton = v_carton, price = v_price, updated_at = now() where id = v_id;
    if not found then raise exception 'الصنف مش موجود'; end if;
  end if;
  perform public.f_price_touch_(u->>'email');
  return jsonb_build_object('id', v_id);
end $$;

create or replace function public.f_price_del(a jsonb, p_id text) returns jsonb language plpgsql as $$
declare u jsonb := auth_user(a);
begin
  if not coalesce((u->>'isAdmin')::boolean, false) then raise exception 'ده للمدير بس'; end if;
  delete from public.price_list where id = p_id::bigint;
  if not found then raise exception 'الصنف مش موجود'; end if;
  perform public.f_price_touch_(u->>'email');
  return jsonb_build_object('id', p_id);
end $$;

create or replace function public.f_price_meta(a jsonb, m jsonb) returns jsonb language plpgsql as $$
declare u jsonb := auth_user(a);
begin
  if not coalesce((u->>'isAdmin')::boolean, false) then raise exception 'ده للمدير بس'; end if;
  insert into public.price_list_meta (id) values (1) on conflict do nothing;
  update public.price_list_meta set
    hotline = coalesce(m->>'hotline', hotline), note = coalesce(m->>'note', note),
    issued = coalesce(to_date(nullif(m->>'issued', ''), 'DD-MM-YYYY'), issued),
    updated_by = u->>'email', updated_at = now() where id = 1;
  if nullif(m->>'renameFrom', '') is not null and nullif(btrim(coalesce(m->>'renameTo', '')), '') is not null then
    update public.price_list set cat = btrim(m->>'renameTo'), updated_at = now() where cat = m->>'renameFrom';
  end if;
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.f_price_list(jsonb), public.f_price_touch_(text), public.f_price_save(jsonb, jsonb), public.f_price_del(jsonb, text), public.f_price_meta(jsonb, jsonb) from public, anon, authenticated;

-- ربطها بالـ api
do $do$
declare d text;
begin
  d := pg_get_functiondef('public.api_core(text, jsonb)'::regprocedure);
  if position('getPriceList' in d) = 0 then
    d := replace(d, $r$    when 'setItemPrice'        then f_set_item_price(g->0, g->>1, g->>2)
$r$, $r$    when 'setItemPrice'        then f_set_item_price(g->0, g->>1, g->>2)
    when 'getPriceList'        then f_price_list(g->0)
    when 'savePriceItem'       then f_price_save(g->0, g->1)
    when 'deletePriceItem'     then f_price_del(g->0, g->>1)
    when 'savePriceMeta'       then f_price_meta(g->0, g->1)
$r$);
    if position('getPriceList' in d) = 0 then raise exception 'api_core anchor not found'; end if;
    execute d;
  end if;
end $do$;

insert into public.price_list_meta (id, issued) values (1, '2026-11-18') on conflict do nothing;
insert into public.price_list (cat, code, name, carton, price, sort) values
('مكاوي','40420','مكواة جافة فاست',6,590,10),
('مكاوي','40405','مكواة جافة 6 رطل 1000 وات',6,693,20),
('مكاوي','40401','مكواة جراند بخار 2600 وات',6,1167,30),
('مكاوي','40450','مكواة جراند ماكس 3000 وات',6,1737,40),
('غلايات','40326','غلاية زجاج إيمريلد',4,770,50),
('غلايات','40306','غلاية كلاسيك 1.7 لتر 2200 وات',6,575,60),
('غلايات','40319','غلاية ستار استانلس 1.8 لتر 1500 وات',6,650,70),
('غلايات','40323','غلاية استانلس جوكر 1.5 لتر 1500 وات',12,445,80),
('عصارات وخلاطات','40513n','عصارة برتقال 50 وات',6,820,90),
('عصارات وخلاطات','40597','عصارة برتقال 100 وات',6,1655,100),
('عصارات وخلاطات','40501n','خلاط باور مطحنتين + فلتر 1000 وات',4,1650,110),
('عصارات وخلاطات','40502','خلاط تربو مطحنتين + فلتر 800 وات',4,1450,120),
('عصارات وخلاطات','40550','خلاط انسباير 600 وات + مطحنتين',4,1272,130),
('عصارات وخلاطات','40573','خلاط بريفكت بلس + كبة',4,1590,140),
('عجانات وكيتشن ماشين','40509n','عجانة سبيد استانلس 4 لتر 600 وات',4,1950,150),
('عجانات وكيتشن ماشين','40566','عجان بريميوم 1200 وات 5 لتر',1,5660,160),
('عجانات وكيتشن ماشين','40582','عجان بريميوم + كبة',1,6490,170),
('عجانات وكيتشن ماشين','40510n','كيتشن ماشين كينج 1000 وات',1,3035,180),
('مكانس','40805n','مكنسة توربين بلس 21 لتر 2600 وات مياه وأتربة — قوة شفط 24 ألف باسكال',1,5260,190),
('مكانس','40808','مكنسة توربين بلس 21 لتر 2600 وات + كبة زجاج',1,5760,200),
('قلايات هوائية','40695','قلاية هيلثي بلس 8 لتر',1,5150,210),
('قلايات هوائية','40696','قلاية هيلثي بلس 8 لتر + كبة زجاج بقشارة',1,5650,220),
('كبة لحمة ومضارب بيض','40565','كبة لحمة 1 لتر 700 وات زجاج بقشارة ثوم',4,1390,230),
('كبة لحمة ومضارب بيض','40580','مضرب بيض 300 وات',12,700,240),
('كبة لحمة ومضارب بيض','40552','مضرب بيض 600 وات',12,845,250),
('أفران','40616','فرن جامبو 36 لتر',1,2950,260),
('أفران','40617','فرن جامبو 45 لتر',1,3100,270),
('أفران','40618','فرن جامبو 50 لتر',1,3390,280),
('دفايات','41111B','دفاية هوائية برستيج أسود',1,1490,290),
('دفايات','41109','دفاية ستايل مروحة 2000 وات',6,1050,300),
('سخانات مسطحة وشوايات','40908','سخان كهربائي مسطح سيراميك',4,995,310),
('سخانات مسطحة وشوايات','40907','سخان كهربائي مسطح 1500 وات',4,890,320),
('سخانات مسطحة وشوايات','40905','شواية روستر 2000 وات',4,955,330),
('مفارم','40558SS','مفرمة جوليا 2000 وات جسم استانلس',2,4020,340),
('مفارم','40558','مفرمة جوليا 2000 وات',2,3595,350),
('مفارم','40558B','مفرمة جوليا 2000 وات أسود',2,3595,360),
('مفارم','40559','مفرمة استانلس إكستريم 2500 وات',2,5450,370),
('مفارم','40560','مفرمة استانلس إكستريم بلس 2500 وات',2,5990,380),
('مفارم','40536','مفرمة روك استانلس',2,4200,390),
('هاند بلندر','40540','هاند بلندر سماش 800 وات',12,1240,400),
('هاند بلندر','40525B','هاند بلندر سماش بلس 800 وات أسود',4,1886,410),
('مراوح سقف','40219','مروحة سقف 56 بوصة فالكون',3,1540,420),
('مراوح سقف','40220','مروحة سقف 56 بوصة فالكون برو ليد',3,1680,430),
('مراوح سقف','40221','مروحة سقف 56 بوصة فالكون ماكس ليد + ريموت',3,1990,440),
('مراوح','40155','مروحة 18 بوصة إير ماكس 3×1',1,1640,450),
('مراوح','40155B','مروحة 18 بوصة إير ماكس 3×1 أسود',1,1640,460),
('مراوح','40156','مروحة 18 بوصة إير ماكس 3×1 ريموت',1,1940,470),
('مراوح','40156B','مروحة 18 بوصة إير ماكس 3×1 ريموت أسود',1,1940,480),
('مراوح','40150','مروحة 16 بوصة إير برو 3×1',1,1440,490),
('مراوح','40150B','مروحة 16 بوصة إير برو 3×1 أسود',1,1440,500),
('مراوح','40151','مروحة 16 بوصة إير برو 3×1 ريموت',1,1740,510),
('مراوح','40151B','مروحة 16 بوصة إير برو 3×1 ريموت أسود',1,1740,520),
('مراوح','40165','مروحة حائط 18 بوصة شداد جيت ماكس',1,1490,530),
('مراوح','40165B','مروحة حائط 18 بوصة شداد جيت ماكس أسود',1,1490,540),
('مراوح','40166','مروحة حائط 18 بوصة ريموت جيت ماكس',1,1790,550),
('مراوح','40166B','مروحة حائط 18 بوصة ريموت جيت ماكس أسود',1,1790,560),
('مراوح','40160','مروحة حائط 16 بوصة شداد جيت برو',1,1290,570),
('مراوح','40160B','مروحة حائط 16 بوصة شداد جيت برو أسود',1,1290,580),
('مراوح','40161','مروحة حائط 16 بوصة ريموت جيت برو',1,1590,590),
('مراوح','40161B','مروحة حائط 16 بوصة ريموت جيت برو أسود',1,1590,600),
('مراوح','40119','مروحة روكيت 18 بوصة عامود',1,1435,610),
('مراوح','40120','مروحة روكيت 18 بوصة تايمر',1,1585,620),
('مراوح','40121','مروحة روكيت 18 بوصة ريموت',1,1775,630),
('مراوح','40201','مروحة بوكس 16 بوصة',1,1305,640),
('مراوح','40202','مروحة بوكس 14 بوصة',1,1160,650),
('مراوح','40170','مروحة هاي سبيد 12 بوصة',1,1720,660),
('مراوح','40170b','مروحة هاي سبيد 12 بوصة أسود',1,1720,670),
('مراوح','40175','مروحة هاي سبيد 12 بوصة ريموت',1,2050,680),
('مراوح','40175b','مروحة هاي سبيد 12 بوصة ريموت أسود',1,2050,690),
('شفاطات','40206','شفاط اتجاهين بشبكة 20 سم',4,795,700),
('شفاطات','40207','شفاط اتجاهين بشبكة 25 سم',4,990,710),
('شفاطات','40208','شفاط اتجاهين بشبكة 30 سم',4,1160,720),
('سخانات فوري','41112','سخان فوري 9 كيلو وات ديجيتال ريموت',1,8800,730),
('سخانات فوري','41113','سخان فوري 11 كيلو وات ديجيتال ريموت',1,10800,740),
('سخانات فوري','41114','سخان فوري 13 كيلو وات ديجيتال ريموت',1,12300,750),
('سخانات فوري','41115','سخان فوري 24 كيلو وات ديجيتال ريموت',1,16700,760),
('مبردات مياه','40390','مبرد مياه بارد ساخن 2 حنفية أبيض',1,5400,770),
('مبردات مياه','40390b','مبرد مياه بارد ساخن 2 حنفية أسود',1,5500,780),
('مبردات مياه','40390s','مبرد مياه بارد ساخن 2 حنفية سيلفر',1,5900,790),
('مبردات مياه','40391','مبرد مياه بارد ساخن 2 حنفية بكابينة أبيض',1,5700,800),
('مبردات مياه','40391b','مبرد مياه بارد ساخن 2 حنفية بكابينة أسود',1,5800,810),
('مبردات مياه','40391s','مبرد مياه بارد ساخن 2 حنفية بكابينة سيلفر',1,6200,820),
('مبردات مياه','40392','مبرد مياه بارد ساخن 2 حنفية ثلاجة أبيض',1,6750,830),
('مبردات مياه','40392b','مبرد مياه بارد ساخن 2 حنفية ثلاجة أسود',1,6850,840),
('مبردات مياه','40392s','مبرد مياه بارد ساخن 2 حنفية ثلاجة سيلفر',1,7250,850),
('مبردات مياه','40393','مبرد مياه بارد ساخن 3 حنفية بكابينة أبيض',1,5800,860),
('مبردات مياه','40393b','مبرد مياه بارد ساخن 3 حنفية بكابينة أسود',1,5900,870),
('مبردات مياه','40393s','مبرد مياه بارد ساخن 3 حنفية بكابينة سيلفر',1,6300,880),
('مبردات مياه','40394','مبرد مياه بارد ساخن 3 حنفية ثلاجة أبيض',1,6850,890),
('مبردات مياه','40394b','مبرد مياه بارد ساخن 3 حنفية ثلاجة أسود',1,6950,900),
('مبردات مياه','40394s','مبرد مياه بارد ساخن 3 حنفية ثلاجة سيلفر',1,7350,910),
('مبردات هواء','40180','مبرد هواء أنالوج 65 لتر',1,5055,920),
('مبردات هواء','40181','مبرد هواء ديجيتال 65 لتر',1,5280,930),
('مبردات هواء','40182','مبرد هواء أنالوج 85 لتر',1,5600,940),
('مبردات هواء','40183','مبرد هواء ديجيتال 85 لتر',1,5900,950);
