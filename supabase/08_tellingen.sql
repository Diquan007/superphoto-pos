-- =====================================================================
--  Super Photo POS  -  database stap 8: inventarisatie door personeel
--  Plak dit na 07_salaris.sql in Supabase > SQL Editor > Run
--  Vraagt Supabase naar RLS: kies "Run and enable RLS" (beide knoppen werken). Mag later opnieuw gedraaid worden.
--
--  Het personeel vult op het tabblad Voorraad in hoeveel stuks het telt (per winkel of magazijn).
--  Dat verandert de voorraad NIET. De beheerder ziet de getelde aantallen in Beheer > Voorraad >
--  Telling invoeren, vergelijkt ze met het systeem en slaat de telling op met de beheerderspincode.
--  Dat kan per artikel (knop Opslaan op de regel) of alles tegelijk (Telling opslaan). Pas dan wordt
--  de voorraad aangepast en gelden die tellingen van het personeel als verwerkt.
-- =====================================================================

create table if not exists app.staff_counts (
  id           bigserial primary key,
  store_code   text not null references app.stores(code),
  location     text not null references app.locations(code),
  stock_no     text not null references app.products(stock_no),
  qty          int not null check (qty >= 0),
  staff        text,
  created_at   timestamptz not null default now(),
  processed_at timestamptz                       -- gezet zodra de beheerder de telling opslaat
);
create index if not exists staff_counts_open on app.staff_counts(location, stock_no) where processed_at is null;
revoke all on app.staff_counts from public;
revoke all on all sequences in schema app from public;

-- Personeel: getelde aantallen versturen (alleen eigen winkel, of het magazijn vanuit Mahony)
create or replace function public.pos_submit_count(p_token uuid, p_location text, p_items jsonb, p_staff text) returns jsonb
language plpgsql security definer set search_path = app, public, extensions as $$
declare v_store text := app.check_session(p_token, 'terminal'); it jsonb; v_n int := 0;
begin
  if p_location is distinct from v_store and not (p_location = 'MAG' and v_store = 'MAH') then
    perform app.err('U kunt alleen tellen in uw eigen winkel of het magazijn.');
  end if;
  if jsonb_array_length(coalesce(p_items, '[]'::jsonb)) = 0 then perform app.err('Er is niets ingevuld.'); end if;
  for it in select * from jsonb_array_elements(p_items) loop
    if not exists (select 1 from app.products where stock_no = it->>'stock_no' and track_stock) then
      perform app.err('Onbekend stocknummer: ' || coalesce(it->>'stock_no', '?'));
    end if;
    if (it->>'qty')::int is null or (it->>'qty')::int < 0 then perform app.err('Alleen hele getallen van 0 of meer.'); end if;
    insert into app.staff_counts(store_code, location, stock_no, qty, staff)
    values (v_store, p_location, it->>'stock_no', (it->>'qty')::int, left(p_staff, 50));
    v_n := v_n + 1;
  end loop;
  return jsonb_build_object('ok', true, 'count', v_n);
end $$;

-- Beheerder: nog niet verwerkte tellingen voor een locatie (per artikel de laatste)
create or replace function public.pos_admin_pending_counts(p_token uuid, p_location text) returns jsonb
language plpgsql security definer set search_path = app, public, extensions as $$
declare r jsonb;
begin
  perform app.check_session(p_token, 'admin');
  select coalesce(jsonb_agg(jsonb_build_object('stock_no', x.stock_no, 'qty', x.qty, 'staff', x.staff, 'created_at', x.created_at)), '[]'::jsonb) into r
  from (select distinct on (stock_no) stock_no, qty, staff, created_at from app.staff_counts
        where location = p_location and processed_at is null order by stock_no, created_at desc) x;
  return r;
end $$;

-- Telling opslaan (beheerder): zoals voorheen, en de tellingen van het personeel voor die locatie
-- gelden daarna als verwerkt.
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
    v_n := v_n + 1;
  end loop;
  -- alleen de opgeslagen artikelen gelden als verwerkt (ook bij opslaan per regel)
  update app.staff_counts set processed_at = now()
  where location = p_location and processed_at is null
    and stock_no in (select it2->>'stock_no' from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) it2 where (it2->>'qty')::int is not null);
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
