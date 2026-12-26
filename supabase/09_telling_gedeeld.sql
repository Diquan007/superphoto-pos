-- =====================================================================
--  Super Photo POS  -  database stap 9: gedeelde kolom "Geteld"
--  Plak dit na 08_tellingen.sql in Supabase > SQL Editor > Run.
--  Vraagt Supabase naar Row Level Security: kies "Run and enable RLS" (beide knoppen werken;
--  de tabel is alleen bereikbaar via de functies hieronder). Mag later opnieuw gedraaid worden.
--
--  Eén telling per locatie en artikel. Het personeel (tabblad Voorraad) en de beheerder
--  (Beheer > Voorraad) vullen dezelfde kolom in; elk getal wordt meteen bewaard en beide
--  schermen halen elke 5 seconden de nieuwe getallen op. Het laatst ingevulde getal geldt.
--  De voorraad zelf verandert pas als de beheerder de telling opslaat; daarna is het vak weer leeg.
-- =====================================================================

create table if not exists app.count_sheet (
  location   text not null references app.locations(code),
  stock_no   text not null references app.products(stock_no),
  qty        int not null check (qty >= 0),
  updated_at timestamptz not null default now(),
  primary key (location, stock_no)
);
revoke all on app.count_sheet from public;

-- Tellingen die met stap 8 al verstuurd maar nog niet verwerkt zijn, overnemen (laatste per artikel)
do $$
begin
  if to_regclass('app.staff_counts') is not null then
    insert into app.count_sheet(location, stock_no, qty, updated_at)
    select distinct on (location, stock_no) location, stock_no, qty, created_at
    from app.staff_counts where processed_at is null
    order by location, stock_no, created_at desc
    on conflict (location, stock_no) do nothing;
    update app.staff_counts set processed_at = now() where processed_at is null;
  end if;
end $$;

-- Welke locaties mag deze kassa tellen: de eigen winkel, en vanuit Mahony ook het magazijn
create or replace function app.count_location_ok(p_store text, p_location text) returns boolean
language sql immutable as $$ select p_location = p_store or (p_location = 'MAG' and p_store = 'MAH') $$;

create or replace function app.count_sheet_json(p_location text) returns jsonb
language sql stable security definer set search_path = app, public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('stock_no', stock_no, 'qty', qty)), '[]'::jsonb)
  from app.count_sheet where location = p_location
$$;

create or replace function app.count_sheet_set(p_location text, p_stock_no text, p_qty int) returns void
language plpgsql security definer set search_path = app, public, extensions as $$
begin
  if not exists (select 1 from app.products where stock_no = p_stock_no and track_stock) then
    perform app.err('Onbekend stocknummer: ' || coalesce(p_stock_no, '?'));
  end if;
  if p_qty is null then
    delete from app.count_sheet where location = p_location and stock_no = p_stock_no;
  elsif p_qty < 0 then
    perform app.err('Alleen hele getallen van 0 of meer.');
  else
    insert into app.count_sheet(location, stock_no, qty, updated_at) values (p_location, p_stock_no, p_qty, now())
    on conflict (location, stock_no) do update set qty = excluded.qty, updated_at = now();
  end if;
end $$;

-- Personeel (kassa-sessie)
create or replace function public.pos_count_sheet(p_token uuid, p_location text) returns jsonb
language plpgsql security definer set search_path = app, public, extensions as $$
declare v_store text := app.check_session(p_token, 'terminal');
begin
  if not app.count_location_ok(v_store, p_location) then perform app.err('U kunt alleen tellen in uw eigen winkel of het magazijn.'); end if;
  return app.count_sheet_json(p_location);
end $$;

create or replace function public.pos_set_count(p_token uuid, p_location text, p_stock_no text, p_qty int) returns jsonb
language plpgsql security definer set search_path = app, public, extensions as $$
declare v_store text := app.check_session(p_token, 'terminal');
begin
  if not app.count_location_ok(v_store, p_location) then perform app.err('U kunt alleen tellen in uw eigen winkel of het magazijn.'); end if;
  perform app.count_sheet_set(p_location, p_stock_no, p_qty);
  return jsonb_build_object('ok', true);
end $$;

-- Beheerder
create or replace function public.pos_admin_count_sheet(p_token uuid, p_location text) returns jsonb
language plpgsql security definer set search_path = app, public, extensions as $$
begin
  perform app.check_session(p_token, 'admin');
  return app.count_sheet_json(p_location);
end $$;

create or replace function public.pos_admin_set_count(p_token uuid, p_location text, p_stock_no text, p_qty int) returns jsonb
language plpgsql security definer set search_path = app, public, extensions as $$
begin
  perform app.check_session(p_token, 'admin');
  if not exists (select 1 from app.locations where code = p_location) then perform app.err('Onbekende locatie.'); end if;
  perform app.count_sheet_set(p_location, p_stock_no, p_qty);
  return jsonb_build_object('ok', true);
end $$;

-- Telling opslaan (beheerder, per regel of alles): voorraad bijwerken en die vakken weer leegmaken
create or replace function public.pos_admin_count(p_token uuid, p_location text, p_items jsonb, p_note text) returns jsonb
language plpgsql security definer set search_path = app, public, extensions as $$
declare it jsonb; v_n int := 0;
begin
  perform app.check_session(p_token, 'admin');
  if not exists (select 1 from app.locations where code = p_location) then perform app.err('Onbekende locatie.'); end if;
  for it in select * from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) loop
    if not exists (select 1 from app.products where stock_no = it->>'stock_no') then perform app.err('Onbekend stocknummer ' || (it->>'stock_no')); end if;
    if (it->>'qty')::int is null then continue; end if;
    perform app.set_stock(p_location, it->>'stock_no', (it->>'qty')::int, 'telling', p_note);
    delete from app.count_sheet where location = p_location and stock_no = it->>'stock_no';
    v_n := v_n + 1;
  end loop;
  return jsonb_build_object('ok', true, 'count', v_n);
end $$;

-- ===================== rechten =====================
revoke all on all functions in schema app from public;
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'pos\_%' loop
    execute format('revoke all on function %s from public', f.sig);
    if exists (select 1 from pg_roles where rolname = 'anon') then
      execute format('grant execute on function %s to anon, authenticated', f.sig);
    end if;
  end loop;
end $$;
