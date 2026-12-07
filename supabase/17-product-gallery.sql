-- 17) Extra product photos: other angles, and shapes / colours the customer chooses (each may have its own sub code).
-- Run in Supabase → SQL Editor. It includes everything from 16-seasonal-offers.sql, so 16 is not needed separately.
-- Safe to run again (it only replaces functions).
--
-- data.gal: [{img, kind, label, label_en, sku}]
--   kind 'angle' – another photo of the same product (no choice)
--   kind 'opt'   – a shape / colour the customer must choose (label required); older photos without kind count as 'opt' when named.
--   sku          – optional sub code of that shape / colour in the stock system. When set, the order takes stock from
--                  that sub code and the order line carries it; the shop shows that shape as sold out on its own.
--                  Without a sub code the shape shares the size's code and quantity.
-- Each order line also keeps 'img' (the chosen photo, else the size / product photo) so the order shows what was picked.
-- Checkout: phone (8+ digits) and address are required (address may be empty only for a pickup zone).
-- The order line shows the choice after the size, e.g. «قطعة – قلب», and keeps 'g' (photo number) and 'pick' (its name).

-- seasonal discount of a product today (same as file 16)
create or replace function public.shop_offer(p jsonb, s jsonb default null) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(max(least(greatest((x->>'off')::numeric, 0), 90)), 0)
    from jsonb_array_elements(case when jsonb_typeof(coalesce(s, (select data from settings where id = 1))->'seasons') = 'array'
                                   then coalesce(s, (select data from settings where id = 1))->'seasons' else '[]'::jsonb end) x
   where coalesce((x->>'on')::boolean, false)
     and coalesce(x->>'off', '') ~ '^[0-9]+(\.[0-9]+)?$' and (x->>'off')::numeric > 0
     and coalesce(x->>'from', '') ~ '^\d{4}-\d{2}-\d{2}$' and coalesce(x->>'to', '') ~ '^\d{4}-\d{2}-\d{2}$'
     and (now() at time zone 'Asia/Amman')::date between (x->>'from')::date and (x->>'to')::date
     and (   x->'pick'->>'*' = '*'
          or x->'pick'->>(p->>'cat') = '*'
          or (jsonb_typeof(x->'pick'->(p->>'cat')) = 'array' and x->'pick'->(p->>'cat') ? coalesce(p->>'sub', ''))
          or (coalesce(x->>'tag', '') <> '' and jsonb_typeof(p->'tags') = 'array' and p->'tags' ? (x->>'tag')))
$$;
revoke all on function public.shop_offer(jsonb, jsonb) from public;


create or replace function public.gal_is_opt(g jsonb) returns boolean
language sql immutable as $$
  select coalesce(g->>'img', '') <> '' and coalesce(trim(g->>'label'), '') <> ''
         and coalesce(g->>'kind', 'opt') = 'opt';
$$;

-- stock of each size, and now of each shape / colour that has its own sub code
create or replace function public.web_stock_fix(d jsonb) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare out jsonb := '[]'::jsonb; v jsonb; q numeric; pr numeric; mk numeric;
begin
  if d->'vars' is null or jsonb_typeof(d->'vars') <> 'array' then return d; end if;
  select coalesce(nullif(data->>'markup','')::numeric, 0) into mk from settings where id = 1;
  mk := coalesce(mk, 0);
  for v in select value from jsonb_array_elements(d->'vars') loop
    q := null; pr := null;
    if coalesce(v->>'sku','') <> '' then
      select greatest(floor(i.qty), 0), i.price into q, pr from inv_items i
       where i.barcode = trim(v->>'sku') or i.code = trim(v->>'sku')
       order by (i.barcode = trim(v->>'sku')) desc limit 1;   -- a barcode match wins over a Trust code
    end if;
    if q is not null then
      v := jsonb_set(v, '{stock}', to_jsonb(q));
      if pr is not null and pr > 0 then v := jsonb_set(v, '{price}', to_jsonb(public.round5(pr * (1 + mk / 100)))); end if;
    end if;
    out := out || jsonb_build_array(v);
  end loop;
  d := jsonb_set(d, '{vars}', out);
  if jsonb_typeof(d->'gal') = 'array' then
    out := '[]'::jsonb;
    for v in select value from jsonb_array_elements(d->'gal') loop
      q := null;
      if coalesce(trim(v->>'sku'), '') <> '' then
        select greatest(floor(i.qty), 0) into q from inv_items i
         where i.barcode = trim(v->>'sku') or i.code = trim(v->>'sku')
         order by (i.barcode = trim(v->>'sku')) desc limit 1;
      end if;
      v := case when q is null then v - 'stock' else jsonb_set(v, '{stock}', to_jsonb(q)) end;
      out := out || jsonb_build_array(v);
    end loop;
    d := jsonb_set(d, '{gal}', out);
  end if;
  return d;
end $$;

-- a stock change on a sub code refreshes the products that use it
create or replace function public.inv_sync_web(it public.inv_items) returns void
language plpgsql security definer set search_path = public as $$
begin
  update products set updated_at = now(), data = data
   where exists (select 1 from jsonb_array_elements(data->'vars') v where trim(v->>'sku') in (it.barcode, it.code))
      or (jsonb_typeof(data->'gal') = 'array'
          and exists (select 1 from jsonb_array_elements(data->'gal') g where trim(g->>'sku') in (it.barcode, it.code)));
end $$;

create or replace function public.place_order(payload jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  s jsonb; z jsonb; it jsonb; p jsonb; v jsonb;
  pid text; vi int; q int; gi int; g jsonb; pk text; gsku text; price numeric; was numeric; off numeric; stock numeric; inv bigint; iq numeric; bp numeric; mk numeric;
  lines jsonb := '[]'::jsonb; subtotal numeric := 0; fee numeric := 0;
  intl boolean; free_over numeric; c jsonb; new_code text;
begin
  select data into s from settings where id = 1;
  z := s->'zones'->((payload->>'zone')::int);
  if z is null or (payload->>'zone')::int < 0 then raise exception 'bad_zone'; end if;
  intl := coalesce((z->>'intl')::boolean, false);

  c := payload->'customer';
  if jsonb_typeof(c) <> 'object' then raise exception 'missing_contact'; end if;
  if coalesce(trim(c->>'name'),'') = '' or coalesce(trim(c->>'phone'),'') = '' then raise exception 'missing_contact'; end if;
  -- phone (at least 8 digits) and address are required; the address may be left empty only for pickup from the showroom
  if length(regexp_replace(c->>'phone', '\D', '', 'g')) < 8 then raise exception 'bad_phone'; end if;
  if length(trim(coalesce(c->>'addr', ''))) < 3
     and coalesce(z->>'name', '') || ' ' || coalesce(z->>'name_en', '') !~* '(استلام|pickup)' then raise exception 'missing_address'; end if;
  if length(c->>'name') > 120 or length(c->>'phone') > 30 or length(coalesce(c->>'addr','')) > 400
     or length(coalesce(c->>'note','')) > 1000 or length(coalesce(c->>'country','')) > 80
     or length(coalesce(c->>'city','')) > 80 then raise exception 'too_long'; end if;
  if (select count(*) from orders where created_at > now() - interval '10 minutes'
        and regexp_replace(customer->>'phone', '\D', '', 'g') = regexp_replace(c->>'phone', '\D', '', 'g')) >= 5
     or (select count(*) from orders where created_at > now() - interval '10 minutes') >= 40
  then raise exception 'too_many_orders'; end if;
  if jsonb_typeof(payload->'items') <> 'array' or jsonb_array_length(payload->'items') = 0
     or jsonb_array_length(payload->'items') > 100 then raise exception 'bad_items'; end if;

  new_code := 'SN-' || nextval('order_no');
  for it in select * from jsonb_array_elements(payload->'items') loop
    pid := it->>'pid'; vi := (it->>'vi')::int; q := (it->>'q')::int;
    if q is null or q < 1 or q > 100000 then raise exception 'bad_qty'; end if;
    if vi is null or vi < 0 then raise exception 'bad_variant:%', pid; end if;
    select data into p from products where id = pid for update;
    if p is null or not coalesce((p->>'visible')::boolean, true) or coalesce((p->>'ask')::boolean, false) then
      raise exception 'unavailable:%', pid; end if;
    v := p->'vars'->vi;
    if v is null then raise exception 'bad_variant:%', pid; end if;
    -- chosen photo (shape / colour) from the product's extra photos
    gi := null; pk := null;
    gsku := null; g := null;
    if coalesce(it->>'g', '') ~ '^\d+$' then
      gi := (it->>'g')::int; g := p->'gal'->gi;
      if g is null or not public.gal_is_opt(g) then raise exception 'bad_variant:%', pid; end if;
      pk := left(trim(g->>'label'), 80);
      gsku := nullif(trim(coalesce(g->>'sku', '')), '');
    elsif exists (select 1 from jsonb_array_elements(case when jsonb_typeof(p->'gal') = 'array' then p->'gal' else '[]'::jsonb end) x
                   where public.gal_is_opt(x.value)) then
      raise exception 'pick_needed:%', pid;
    end if;
    price := (v->>'price')::numeric;
    if price is null or price < 0 then raise exception 'unavailable:%', pid; end if;
    off := public.shop_offer(p, s);
    was := price;
    if off > 0 then price := round(price * (1 - off / 100), 3); end if;
    inv := null;
    if gsku is not null then inv := public.inv_item_for_sku(gsku); end if;      -- the shape's own sub code
    if inv is null then inv := public.inv_item_for_sku(v->>'sku'); gsku := null; end if;
    if inv is not null then
      select i.qty, i.price into iq, bp from inv_items i where i.id = inv for update;
      if floor(iq) < q then raise exception 'out_of_stock:%', pid; end if;
      insert into inv_moves (item_id, delta, kind, channel, ref, unit_price, by_name)
      values (inv, -q, 'online_sale', 'website', new_code, price, 'website');
    else
      bp := null; gsku := null;
      stock := nullif(v->>'stock','')::numeric;
      if stock is not null then
        if stock < q then raise exception 'out_of_stock:%', pid; end if;
        update products set data = jsonb_set(data, array['vars', vi::text, 'stock'], to_jsonb(stock - q)), updated_at = now() where id = pid;
      end if;
    end if;
    subtotal := subtotal + price * q;
    lines := lines || (jsonb_build_object('pid', pid, 'vi', vi, 'sku', coalesce(gsku, v->>'sku'), 'inv', inv, 'name', p->>'name', 'v', concat_ws(' – ', v->>'label', pk), 'price', price, 'base', bp, 'q', q)
             || case when off > 0 then jsonb_build_object('was', was, 'off', off) else '{}'::jsonb end
             || case when pk is not null then jsonb_build_object('g', gi, 'pick', pk) else '{}'::jsonb end
             || jsonb_build_object('img', coalesce(nullif(g->>'img', ''), nullif(v->>'img', ''), nullif(p->>'img', ''),
                                                    (select nullif(x->>'img', '') from jsonb_array_elements(p->'vars') x where coalesce(x->>'img', '') <> '' limit 1),
                                                    (select nullif(x->>'img', '') from jsonb_array_elements(case when jsonb_typeof(p->'gal') = 'array' then p->'gal' else '[]'::jsonb end) x where coalesce(x->>'img', '') <> '' limit 1))));
  end loop;

  free_over := nullif(s->>'freeOver','')::numeric;
  if intl then fee := 0;
  elsif free_over is not null and free_over > 0 and subtotal >= free_over then fee := 0;
  else fee := coalesce((z->>'fee')::numeric, 0); end if;

  insert into orders (code, customer, items, sub, fee, total)
  values (new_code,
          jsonb_build_object('name', trim(c->>'name'), 'phone', c->>'phone', 'addr', c->>'addr', 'note', c->>'note',
                             'country', c->>'country', 'city', c->>'city', 'lang', c->>'lang',
                             'zone', z->>'name', 'intl', intl),
          lines, subtotal, fee, subtotal + fee);
  return jsonb_build_object('code', new_code, 'sub', subtotal, 'fee', fee, 'total', subtotal + fee, 'intl', intl);
end $$;
revoke all on function public.place_order(jsonb) from public;
grant execute on function public.place_order(jsonb) to anon, authenticated;

-- offersReady: the database applies seasonal discounts (file 16). galReady: orders keep the chosen photo (this file).
create or replace function public.shop_catalog() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'settings', (select data || '{"offersReady": true, "galReady": true}'::jsonb from settings where id = 1),
    'products', coalesce((
      select jsonb_agg(
               (p.data - 'src') - array_remove(array[
                 case when coalesce(p.data->>'desc', '') = '' then 'desc' end,
                 case when coalesce(p.data->>'desc_en', '') = '' then 'desc_en' end,
                 case when coalesce(p.data->'tags', '[]'::jsonb) = '[]'::jsonb then 'tags' end,
                 case when coalesce(p.data->>'img', '') = '' then 'img' end
               ], null)
               order by p.sort, p.id)
        from products p
       where coalesce((p.data->>'visible')::boolean, true)
    ), '[]'::jsonb),
    'at', now());
$$;
revoke all on function public.shop_catalog() from public;
grant execute on function public.shop_catalog() to anon, authenticated;

-- refresh stock on products that already use sub codes
update products set data = data where jsonb_typeof(data->'gal') = 'array';
