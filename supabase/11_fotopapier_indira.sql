-- =====================================================================
--  Super Photo POS  -  fotopapier Indira automatisch aftrekken
--  Plak dit in Supabase > SQL Editor > New query > Run. Mag vaker worden uitgevoerd.
--  Er worden geen aantallen, prijzen of verkopen gewijzigd; het geldt voor nieuwe verkopen.
--  Alleen als bij Door Indira staat. A3 (1803): ook bij orders van Mahony. 10x15 (1806): alleen bij verkoop in Indira.
--  Let op: vervangt pos_submit_sale, pos_admin_void en pos_catalog uit 02_functions.sql. Wordt dat bestand ooit
--  opnieuw uitgevoerd, voer dit bestand daarna ook opnieuw uit.
-- =====================================================================
begin;
alter table app.products add column if not exists ind_paper_no text references app.products(stock_no);
alter table app.products add column if not exists ind_paper_qty int not null default 1 check (ind_paper_qty > 0);
alter table app.products add column if not exists ind_paper_mah boolean not null default false;  -- ook bij orders van Mahony die Indira maakt
alter table app.sale_lines add column if not exists paper_no text;
alter table app.sale_lines add column if not exists paper_qty int;
alter table app.sale_lines add column if not exists paper_location text;

update app.products set ind_paper_no = '1806', ind_paper_qty = 1 where stock_no in ('1050','1051','1200','1250','1350','1351','1352','1353');
update app.products set ind_paper_no = '1803', ind_paper_qty = 1, ind_paper_mah = true where stock_no in ('1112','1113','1114','1383','1370','1254','1259','1255','1204','1205','1206','1310','1306','1303','1367','1368');

create or replace function public.pos_submit_sale(p_token uuid, p_sale jsonb) returns jsonb
language plpgsql security definer set search_path = app, public, extensions as $$
declare
  v_store text := app.check_session(p_token, 'terminal');
  st app.stores;
  v_client uuid := (p_sale->>'client_id')::uuid;
  v_existing bigint;
  v_at timestamptz := app.clamp_time((p_sale->>'sold_at')::timestamptz);
  v_line jsonb; v_prod app.products; v_qty int; v_price numeric;
  v_subtotal numeric := 0; v_discount numeric; v_total numeric; v_paid numeric; v_received numeric;
  v_method text; v_mismatch boolean := false;
  v_sale_id bigint; v_trans bigint; v_customer uuid; v_cname text; v_cphone text;
  v_n int := 0; v_count int; v_alloc numeric := 0; v_net numeric; v_after int;
  v_paper record;
  v_warn jsonb := '[]'::jsonb; v_lines jsonb := '[]'::jsonb;
begin
  if v_client is null then perform app.err('client_id ontbreekt'); end if;
  select id into v_existing from app.sales where client_id = v_client;
  if v_existing is not null then
    return jsonb_build_object('duplicate', true, 'sale', app.sale_json(v_existing), 'warnings', '[]'::jsonb);
  end if;
  select * into st from app.stores where code = v_store;

  v_count := jsonb_array_length(coalesce(p_sale->'lines', '[]'::jsonb));
  if v_count = 0 then perform app.err('De bon is leeg.'); end if;

  -- regels controleren
  for v_line in select * from jsonb_array_elements(p_sale->'lines') loop
    select * into v_prod from app.products where stock_no = v_line->>'stock_no';
    if not found then perform app.err('Onbekend artikel: ' || coalesce(v_line->>'stock_no', '?')); end if;
    if v_prod.only_store is not null and v_prod.only_store <> v_store then
      perform app.err(v_prod.name || ' is niet te koop in deze winkel.');
    end if;
    v_qty := (v_line->>'qty')::int;
    if v_qty is null or v_qty <= 0 or v_qty > 10000 then perform app.err('Ongeldig aantal bij ' || v_prod.name); end if;
    v_price := round(coalesce((v_line->>'price')::numeric, v_prod.price), 2);
    if v_price < 0 then perform app.err('Ongeldige prijs bij ' || v_prod.name); end if;
    if v_price <> v_prod.price and v_price <> app.price_at(v_prod.stock_no, v_at) then v_mismatch := true; end if;
    v_subtotal := v_subtotal + v_price * v_qty;
    v_lines := v_lines || jsonb_build_object('p', to_jsonb(v_prod), 'qty', v_qty, 'price', v_price);
  end loop;

  v_discount := round(coalesce((p_sale->>'discount')::numeric, 0), 2);
  if v_discount < 0 or v_discount > v_subtotal then perform app.err('Ongeldige korting.'); end if;
  v_total := v_subtotal - v_discount;
  v_paid := round(coalesce((p_sale->>'paid')::numeric, v_total), 2);
  if v_paid < 0 or v_paid > v_total then perform app.err('Het betaalde bedrag klopt niet.'); end if;
  v_method := nullif(p_sale->>'payment_method', '');
  if v_paid > 0 and (v_method is null or not (v_method = any(st.payment_methods))) then
    perform app.err('Deze betaalwijze is niet toegestaan in deze winkel.');
  end if;
  if v_paid = 0 then v_method := null; end if;
  v_received := round((p_sale->>'cash_received')::numeric, 2);
  if v_method = 'cash' and v_received is not null and v_received < v_paid then
    perform app.err('Ontvangen contant is minder dan het te betalen bedrag.');
  end if;
  if v_method is distinct from 'cash' then v_received := null; end if;

  -- klant
  v_customer := nullif(p_sale->>'customer_id', '')::uuid;
  v_cname := nullif(trim(coalesce(p_sale->>'customer_name', '')), '');
  v_cphone := nullif(trim(coalesce(p_sale->>'customer_phone', '')), '');
  if v_customer is not null and not exists (select 1 from app.customers where id = v_customer) then v_customer := null; end if;
  if v_customer is null and v_cname is not null then
    select id into v_customer from app.customers
      where lower(name) = lower(v_cname) and coalesce(phone, '') = coalesce(v_cphone, '') limit 1;
    if v_customer is null then
      insert into app.customers(name, phone, created_store) values (left(v_cname, 100), left(coalesce(v_cphone, ''), 40), v_store)
      returning id into v_customer;
    end if;
  end if;
  if v_customer is not null then select name, phone into v_cname, v_cphone from app.customers where id = v_customer; end if;

  v_trans := app.next_trans_no(v_store);
  insert into app.sales(trans_no, store_code, client_id, kind, sold_at, staff, customer_id, customer_name, customer_phone,
                        subtotal, discount, total, payment_method, paid, cash_received, change_given,
                        pickup_at, route_van, route_door, route_afh, comment, price_mismatch)
  values (v_trans, v_store, v_client, 'sale', v_at, left(p_sale->>'staff', 50), v_customer, v_cname, v_cphone,
          v_subtotal, v_discount, v_total, v_method, v_paid, v_received,
          case when v_received is not null then v_received - v_paid end,
          (p_sale->>'pickup_at')::timestamptz,
          coalesce(nullif(p_sale->>'route_van', ''), v_store),
          coalesce(nullif(p_sale->>'route_door', ''), v_store),
          coalesce(nullif(p_sale->>'route_afh', ''), v_store),
          left(nullif(trim(coalesce(p_sale->>'comment', '')), ''), 500), v_mismatch)
  returning id into v_sale_id;

  for v_line in select * from jsonb_array_elements(v_lines) loop
    v_n := v_n + 1;
    v_qty := (v_line->>'qty')::int; v_price := (v_line->>'price')::numeric;
    if v_n = v_count then v_net := v_total - v_alloc;
    else v_net := case when v_subtotal = 0 then 0 else round(v_price * v_qty * v_total / v_subtotal, 2) end;
         v_alloc := v_alloc + v_net; end if;
    insert into app.sale_lines(sale_id, line_no, stock_no, name, unit_price, qty, line_total, net_total, stock_location, dnp)
    values (v_sale_id, v_n, v_line->'p'->>'stock_no', v_line->'p'->>'name', v_price, v_qty, v_price * v_qty, v_net,
            case when (v_line->'p'->>'track_stock')::boolean then st.shop_location end,
            (v_line->'p'->>'dnp_pasfoto')::boolean);
    if (v_line->'p'->>'track_stock')::boolean then
      v_after := app.add_stock(st.shop_location, v_line->'p'->>'stock_no', -v_qty, 'verkoop', v_trans::text, null);
      if v_after <= (v_line->'p'->>'min_stock')::int then
        v_warn := v_warn || jsonb_build_object('stock_no', v_line->'p'->>'stock_no', 'name', v_line->'p'->>'name', 'qty', v_after);
      end if;
    end if;
  end loop;

  -- fotopapier van Indira: alleen als bij Door Indira staat. A3 ook bij orders van Mahony, 10x15 alleen bij verkoop in Indira
  begin
    update app.sale_lines l set paper_no = p.ind_paper_no, paper_qty = l.qty * p.ind_paper_qty, paper_location = 'IND'
      from app.products p where l.sale_id = v_sale_id and p.stock_no = l.stock_no and p.ind_paper_no is not null
        and (v_store = 'IND' or p.ind_paper_mah) and coalesce(nullif(p_sale->>'route_door', ''), v_store) = 'IND';
    for v_paper in select l.paper_no, sum(l.paper_qty)::int as qty, p.name, p.min_stock
                   from app.sale_lines l join app.products p on p.stock_no = l.paper_no
                   where l.sale_id = v_sale_id and l.paper_no is not null group by 1, 3, 4 order by 1 loop
      v_after := app.add_stock('IND', v_paper.paper_no, -v_paper.qty, 'verkoop', v_trans::text, 'fotopapier');
      if v_after <= v_paper.min_stock then
        v_warn := v_warn || jsonb_build_object('stock_no', v_paper.paper_no, 'name', v_paper.name, 'qty', v_after);
      end if;
    end loop;
  end;

  return jsonb_build_object('duplicate', false, 'sale', app.sale_json(v_sale_id), 'warnings', v_warn);
end $$;

create or replace function public.pos_admin_void(p_token uuid, p_trans_no bigint, p_reason text) returns jsonb
language plpgsql security definer set search_path = app, public, extensions as $$
declare s app.sales; l app.sale_lines; v_ids bigint[]; v_id bigint; v_restored jsonb := '[]'::jsonb; v_voided jsonb := '[]'::jsonb;
begin
  perform app.check_session(p_token, 'admin');
  if coalesce(trim(p_reason), '') = '' then perform app.err('Vul een reden in.'); end if;
  select * into s from app.sales where trans_no = p_trans_no for update;
  if not found then perform app.err('Transactie ' || p_trans_no || ' niet gevonden.'); end if;
  if s.voided then perform app.err('Deze transactie is al vervallen.'); end if;
  v_ids := array[s.id] || coalesce((select array_agg(id) from app.sales where ref_sale_id = s.id and kind = 'balance' and not voided), '{}');
  foreach v_id in array v_ids loop
    update app.sales set voided = true, voided_at = now(), void_reason = left(trim(p_reason), 300) where id = v_id;
    v_voided := v_voided || to_jsonb((select trans_no from app.sales where id = v_id));
    for l in select * from app.sale_lines where sale_id = v_id and stock_location is not null loop
      perform app.add_stock(l.stock_location, l.stock_no, l.qty, 'vervallen',
                            (select trans_no from app.sales where id = v_id)::text, p_reason);
      v_restored := v_restored || jsonb_build_object('stock_no', l.stock_no, 'name', l.name, 'qty', l.qty, 'location', l.stock_location);
    end loop;
    -- fotopapier gaat ook terug
    for l in select * from app.sale_lines where sale_id = v_id and paper_no is not null loop
      perform app.add_stock(l.paper_location, l.paper_no, l.paper_qty, 'vervallen',
                            (select trans_no from app.sales where id = v_id)::text, p_reason);
      v_restored := v_restored || jsonb_build_object('stock_no', l.paper_no,
        'name', (select name from app.products where stock_no = l.paper_no), 'qty', l.paper_qty, 'location', l.paper_location);
    end loop;
  end loop;
  return jsonb_build_object('ok', true, 'voided', v_voided, 'restored', v_restored);
end $$;
create or replace function public.pos_catalog(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = app, public, extensions as $$
declare v_store text := app.check_session(p_token, 'terminal');
begin
  return jsonb_build_object(
    'generated_at', now(),
    'store', (select jsonb_build_object('code', code, 'name', name, 'address', address, 'phone', phone,
                     'payment_methods', payment_methods, 'receipt_width_mm', receipt_width_mm, 'staff', staff)
              from app.stores where code = v_store),
    'products', coalesce((select jsonb_agg(jsonb_build_object(
        'stock_no', p.stock_no, 'name', p.name, 'price', p.price, 'category', p.category,
        'track_stock', p.track_stock, 'sellable', p.sellable, 'dnp', p.dnp_pasfoto, 'min_stock', p.min_stock,
        'ask_door', p.ind_paper_mah,          -- Mahony: vragen of Indira het maakt
        'qty', (select qty from app.stock s where s.location = v_store and s.stock_no = p.stock_no),
        'qty_mag', (select qty from app.stock s where s.location = 'MAG' and s.stock_no = p.stock_no))
        order by p.sort_order, p.stock_no)
      from app.products p
      where p.active and (p.only_store is null or p.only_store = v_store)), '[]'::jsonb));
end $$;

commit;

select (select count(*) from app.products where ind_paper_no = '1803') as "Artikelen op A3",
       (select count(*) from app.products where ind_paper_no = '1806') as "Artikelen op 10x15",
       (select qty from app.stock where location = 'IND' and stock_no = '1803') as "Voorraad A3 Indira",
       (select qty from app.stock where location = 'IND' and stock_no = '1806') as "Voorraad 10x15 Indira",
       case when pg_get_functiondef('public.pos_submit_sale(uuid,jsonb)'::regprocedure) like '%ind_paper_mah%' then 'ja' else 'nee' end as "Nieuwe regel actief";
