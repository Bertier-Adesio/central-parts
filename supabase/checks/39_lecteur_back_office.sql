-- Rôle « lecteur » du back office (ADR 0036) : lectures filtrées, aucune écriture, aucune table ouverte.
-- Prérequis : checks précédents (données fictives de 10, 16, 20, 36…). Lancé par tools/test-db.sh.
\set ON_ERROR_STOP 1

create schema if not exists tests;
create or replace function tests.eq(label text, got anyelement, want anyelement) returns void language plpgsql as $$
begin
  if got is distinct from want then raise exception 'ÉCHEC % : obtenu %, attendu %', label, got, want; end if;
  raise notice 'ok  %', label;
end $$;
create or replace function tests.fails(label text, stmt text, code text) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'ÉCHEC % : aucune erreur', label;
exception when others then
  if sqlerrm like 'ÉCHEC%' then raise; end if;
  if sqlstate <> code then raise exception 'ÉCHEC % : erreur % (%), attendu %', label, sqlstate, sqlerrm, code; end if;
  raise notice 'ok  %', label;
end $$;
grant usage on schema tests to authenticated, anon, service_role;
grant execute on all functions in schema tests to service_role, authenticated, anon;

insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-0000000000f1', 'lecteur1@example.test'),
  ('00000000-0000-0000-0000-0000000000f2', 'lecteur2@example.test') on conflict do nothing;
insert into public.back_office_readers (user_id, display_name, see_prices) values
  ('00000000-0000-0000-0000-0000000000f1', 'Lecteur sans prix', false),
  ('00000000-0000-0000-0000-0000000000f2', 'Lecteur avec prix', true);

-- Marqueurs posés dans les champs à masquer.
insert into public.organizations (id, type, name, alias, city, country, currency, lang, profile, kyb, rejected_reason, registered_by, wecom)
values ('LEC-1', 'seller', 'Société du lecteur (fictif)', 'P-LEC-1', 'Shenzhen', 'CN', 'USD', 'zh', 'Distributor', 'rejected', 'MASQUE39 motif', 'MASQUE39openid', 'MASQUE39 wecom');
insert into public.wechat_identities (openid, org_id, label, role) values ('MASQUE39openid', 'LEC-1', 'MASQUE39 contact', 'admin');
insert into public.supplier_decisions (org_id, action, from_status, reason, decided_by) values ('LEC-1', 'rejected', 'pending', 'MASQUE39 motif', 'MASQUE39 auteur');
insert into public.seller_contacts (org_id, name, email, phone, wechat) values ('LEC-1', 'MASQUE39 nom', 'masque39@exemple.test', 'MASQUE39 tel', 'MASQUE39 wechat');
insert into public.lots (id, seller_id, source, sku, mpn, manufacturer, qty, unit_price, currency) values ('LOT-LEC1', 'LEC-1', 'file', 'LEC-1', 'LECTEST1', 'Fabricant fictif', 100, 7.654321, 'USD');
insert into public.lot_price_breaks (lot_id, min_qty, unit_price) values ('LOT-LEC1', 10, 6.543211);

-- Toutes les lectures ouvertes, en un seul texte.
create or replace function tests.reader_dump() returns text language sql as $$
  select concat_ws(E'\n', public.admin_dashboard(), public.admin_suppliers(), public.admin_supplier('LEC-1'), public.admin_supplier_signup('LEC-1'),
    public.admin_supplier_profile('LEC-1'), public.admin_seller_addresses('LEC-1'), public.admin_stock_summary(), public.admin_lots('LEC-1'),
    public.admin_lot_history('LOT-LEC1'), public.admin_offer_validity(), public.admin_requests(null), public.admin_rfq_list(null),
    public.admin_sourcing_list(null), public.admin_sourcing_volunteers(), public.admin_manufacturers(), public.admin_supplier_score('LEC-1'),
    public.admin_offer_views('LEC-1'), public.admin_supplier_data_quality('LEC-1'))
$$;
grant execute on function tests.reader_dump() to authenticated;

-- 1. Administrateur : réponses complètes, comme avant.
set role authenticated; set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000e1';
do $$ declare t text := tests.reader_dump(); begin
  perform tests.eq('administrateur : rôle', public.admin_me()->>'role', 'admin');
  perform tests.eq('administrateur : voit motifs, contacts et prix', t like '%MASQUE39 motif%' and t like '%MASQUE39openid%' and t like '%MASQUE39 tel%' and t like '%7.654321%' and t like '%6.543211%', true);
  perform tests.eq('administrateur : voit les acheteurs', t like '%"buyer_email"%', true);
end $$;
reset role;

-- 2. Lecteurs : tout se lit, rien de sensible ne sort.
set role authenticated;
do $$ declare t text; u text; p boolean; begin
  foreach u in array array['f1', 'f2'] loop
    p := u = 'f2';
    perform set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000' || u, false);
    t := tests.reader_dump();
    perform tests.eq(u || ' : rôle et prix', (public.admin_me()->>'role') || ' ' || (public.admin_me()->>'see_prices'), 'reader ' || p);
    perform tests.eq(u || ' : lit la fiche, les offres et les demandes', t like '%Société du lecteur%' and t like '%LECTEST1%'
      and jsonb_array_length(public.admin_requests(null)->'rows') > 0 and jsonb_array_length(public.admin_rfq_list(null)) > 0
      and jsonb_array_length(public.admin_sourcing_list('')->'rows') > 0, true);
    perform tests.eq(u || ' : aucun marqueur secret', t ~* 'masque39', false);
    perform tests.eq(u || ' : aucun champ acheteur, coordonnée ni note', t ~ '"(buyer_[a-z]+|company|contact|email|phone|wechat|wecom|openid|client|delivery|billing|message|notes?|admin_note|[a-z]*_?reason|by|[a-z_]+_by|labs|token_hash)":'
      and t !~ '"close_reason"', false);
    perform tests.eq(u || ' : adresse e-mail nulle part', t ~ '[a-z0-9.]+@[a-z0-9]+\.[a-z]+', false);
    perform tests.eq(u || ' : prix', t like '%7.654321%' and t like '%6.543211%', p);
    perform tests.eq(u || ' : champs de prix', t ~ '"(unit_price|supplier_unit_price|net|margin|amount_ttc|target_price)":', p);
    perform tests.eq(u || ' : nombre d''offres gardé', (public.admin_lots('LEC-1')->>'total')::int, 1);
  end loop;
end $$;

-- 3. Lecteur : toutes les autres fonctions admin_* le refusent (liste lue dans la base : une nouvelle fonction est testée d'office).
reset role;
create or replace function tests.admin_writes() returns table (stmt text) language sql security definer as $$
  select format('select public.%I(%s)', p.proname, (select string_agg('null::' || format_type(x, null), ', ') from unnest(p.proargtypes::oid[]) x))
    from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname like 'admin\_%' and p.proname <> 'admin_me'
     and position('app.reader_filter(' in p.prosrc) = 0
$$;
grant execute on function tests.admin_writes() to authenticated;
set role authenticated; set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000f2';
do $$ declare s text; n int := 0; begin
  for s in select stmt from tests.admin_writes() loop
    perform tests.fails('lecteur refusé : ' || s, s, '42501'); n := n + 1;
  end loop;
  perform tests.eq('lecteur : écritures testées', n >= 20, true);
  perform tests.eq('lecteur : pas opérateur', app.is_ops(), false);
  perform tests.eq('lecteur : ne voit pas la liste des lecteurs', (select count(*) from public.back_office_readers), 0::bigint);
  perform tests.eq('lecteur : tables fermées', (select count(*) from public.organizations) + (select count(*) from public.lots) + (select count(*) from public.purchase_requests)
    + (select count(*) from public.wechat_identities) + (select count(*) from public.demands), 0::bigint);
end $$;
do $$ begin
  perform tests.fails('lecteur : table des recherches fermée', 'select 1 from public.sourcing_requests', '42501');
  perform tests.fails('lecteur : ne peut pas s''ouvrir les prix', 'update public.back_office_readers set see_prices = true', '42501');
  perform tests.fails('lecteur : ne peut pas devenir administrateur', $s$insert into public.members (user_id, org_id) values (auth.uid(), 'CP')$s$, '42501');
  perform tests.fails('lecteur : corps non filtré inaccessible', 'select app.admin_requests(null)', '42501');
end $$;

-- 4. Autre compte connecté, puis lecteur retiré : refusés.
set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000a2';
do $$ begin perform tests.fails('compte sans rôle : refusé', 'select public.admin_lots()', '42501'); end $$;
reset role;
delete from public.back_office_readers where user_id = '00000000-0000-0000-0000-0000000000f2';
set role authenticated; set request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000f2';
do $$ begin perform tests.fails('lecteur retiré : refusé', 'select public.admin_me()', '42501'); end $$;
reset role;
delete from public.back_office_readers;
drop schema tests cascade;
