-- =====================================================================
--  Super Photo POS  -  database stap 10: goederen onderweg van het magazijn naar Indira
--  Plak dit na 09_telling_gedeeld.sql in Supabase > SQL Editor > Run.
--  Vraagt Supabase naar Row Level Security: kies "Run and enable RLS" (beide knoppen werken).
--  Mag later opnieuw gedraaid worden.
--
--  * Melding "uit magazijn naar Indira" goedgekeurd: alleen het magazijn gaat omlaag;
--    het aantal staat daarna "onderweg naar Indira".
--  * Melding "ontvangen" van Indira goedgekeurd: pas dan gaat de voorraad van Indira omhoog,
--    en het onderweg-aantal van dat artikel gaat omlaag (oudste eerst).
--  * Blijft er iets onderweg (bijv. 4 van 5 ontvangen), dan kan de beheerder die regel afsluiten.
--  * Magazijn naar winkel Mahony en "Verplaatsen" in Beheer blijven in één keer gaan.
-- =====================================================================

alter table app.proposals add column if not exists transit_open int not null default 0;
alter table app.proposals add column if not exists transit_note text;

create or replace function public.pos_admin_handle_proposal(p_token uuid, p_id bigint, p_approve boolean, p_edit jsonb) returns jsonb
language plpgsql security definer set search_path = app, public, extensions as $$
declare pr app.proposals; v_qty int; v_loc text; v_no text; v_ref text; v_left int; t record; v_take int;
begin
  perform app.check_session(p_token, 'admin');
  select * into pr from app.proposals where id = p_id for update;
  if not found or pr.status <> 'pending' then perform app.err('Deze melding is al afgehandeld.'); end if;
  if not p_approve then
    update app.proposals set status = 'rejected', handled_at = now(), result_note = nullif(p_edit->>'result_note', '') where id = p_id;
    return jsonb_build_object('ok', true);
  end if;
  v_qty := coalesce((p_edit->>'qty')::int, pr.qty);
  v_loc := coalesce(nullif(p_edit->>'location', ''), pr.location);
  v_ref := 'melding ' || pr.id;
  if v_qty < 0 then perform app.err('Aantal kan niet negatief zijn.'); end if;
  if pr.kind = 'new_item' then
    v_no := trim(coalesce(p_edit->>'stock_no', ''));
    if v_no = '' then perform app.err('Geef het nieuwe artikel een stocknummer.'); end if;
    perform public.pos_admin_save_product(p_token, jsonb_build_object(
      'stock_no', v_no, 'name', coalesce(nullif(p_edit->>'name', ''), pr.new_name),
      'price', coalesce((p_edit->>'price')::numeric, pr.new_price),
      'category', coalesce(nullif(p_edit->>'category', ''), 'Overig'),
      'only_store', nullif(p_edit->>'only_store', ''),
      'track_stock', true, 'sellable', true, 'active', true), true);
    if v_qty > 0 then perform app.add_stock(v_loc, v_no, v_qty, 'ontvangst', v_ref, pr.note); end if;
    update app.proposals set stock_no = v_no where id = p_id;
  elsif pr.kind = 'receive' then
    if v_qty > 0 then perform app.add_stock(v_loc, pr.stock_no, v_qty, 'ontvangst', v_ref, pr.note); end if;
    -- ontvangen bij Indira: onderweg-aantal van dit artikel verlagen (oudste eerst)
    if v_loc = 'IND' and v_qty > 0 then
      v_left := v_qty;
      for t in select id, transit_open from app.proposals
               where kind = 'transfer' and stock_no = pr.stock_no and transit_open > 0
               order by handled_at, id for update loop
        exit when v_left <= 0;
        v_take := least(v_left, t.transit_open);
        update app.proposals set transit_open = transit_open - v_take where id = t.id;
        v_left := v_left - v_take;
      end loop;
    end if;
  else
    if v_loc = 'MAG' then perform app.err('Een verplaatsing gaat van het magazijn naar een winkel.'); end if;
    if v_qty > 0 then
      perform app.add_stock('MAG', pr.stock_no, -v_qty, 'verplaatsing', v_ref, pr.note);
      if v_loc = 'IND' then
        -- naar Indira: pas bij de ontvangstmelding van Indira optellen
        update app.proposals set transit_open = v_qty where id = p_id;
      else
        perform app.add_stock(v_loc, pr.stock_no, v_qty, 'verplaatsing', v_ref, pr.note);
      end if;
    end if;
  end if;
  update app.proposals set status = 'approved', handled_at = now(), qty = v_qty, location = v_loc,
         result_note = nullif(p_edit->>'result_note', '') where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

-- Wat is onderweg naar Indira (goedgekeurd uit het magazijn, nog niet ontvangen)
create or replace function public.pos_admin_transit(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = app, public, extensions as $$
begin
  perform app.check_session(p_token, 'admin');
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', p.id, 'stock_no', p.stock_no, 'product_name', pr.name, 'qty', p.qty, 'open', p.transit_open,
      'staff', p.staff, 'created_at', p.created_at, 'handled_at', p.handled_at) order by p.handled_at, p.id)
    from app.proposals p left join app.products pr on pr.stock_no = p.stock_no
    where p.kind = 'transfer' and p.transit_open > 0), '[]'::jsonb);
end $$;

-- Rest van een onderweg-regel afsluiten (na uitzoeken); de voorraad verandert niet
create or replace function public.pos_admin_close_transit(p_token uuid, p_id bigint, p_note text) returns jsonb
language plpgsql security definer set search_path = app, public, extensions as $$
begin
  perform app.check_session(p_token, 'admin');
  update app.proposals set transit_note = left(concat_ws(' · ', transit_note,
           transit_open || ' afgesloten' || coalesce(': ' || nullif(trim(p_note), ''), '')), 500),
         transit_open = 0
  where id = p_id and kind = 'transfer' and transit_open > 0;
  if not found then perform app.err('Deze regel is al afgesloten.'); end if;
  return jsonb_build_object('ok', true);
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
