-- Back office /admin/ : rôle « lecteur » (lecture seule), à côté des administrateurs (ADR 0036, complète l'ADR 0018).
-- À appliquer à la main dans le SQL Editor, après 20261111000044 et AVANT de fusionner la PR (ADR 0016).
-- N'ajouter un lecteur qu'APRÈS le déploiement de la fonction « admin » de la même PR : l'ancienne version laisserait
-- passer deux actions (demande de pièce dans WeChat, dépôt d'un logo) contrôlées par une fonction de lecture.
--
-- Principe : tout reste fermé par défaut.
--   - Un lecteur n'est PAS membre de l'organisation Central.Parts : app.is_ops() reste faux, la sécurité par ligne ne lui
--     ouvre aucune table, et app.require_admin(), inchangée, lui refuse toutes les fonctions admin_* qui écrivent.
--   - Seules les lectures listées plus bas l'acceptent (app.require_reader) ; leur réponse passe par app.reader_filter,
--     qui retire les acheteurs, les coordonnées, les notes internes et, sauf see_prices, les prix et les marges.
--   - Une fonction admin_* ajoutée ou réécrite par une migration suivante est de nouveau réservée aux administrateurs
--     tant qu'elle n'est pas passée par app.open_to_readers. Un champ sensible ajouté à une lecture déjà ouverte doit
--     être ajouté à app.reader_filter.
--
-- Rejouable. N'efface ni ne modifie aucune donnée existante.

-- ------------------------------------------------------------ lecteurs
create table if not exists public.back_office_readers (
  user_id      uuid primary key references auth.users on delete cascade,
  display_name text,
  see_prices   boolean not null default false,   -- prix nets, prix acheteurs, marges, chiffre d'affaires
  created_at   timestamptz not null default now()
);
alter table public.back_office_readers enable row level security;
revoke all on public.back_office_readers from anon, authenticated;
grant select on public.back_office_readers to authenticated;
drop policy if exists ops on public.back_office_readers;
create policy ops on public.back_office_readers for select to authenticated using (app.is_ops());

-- Rôle de l'appelant : admin, reader (prix masqués) ou reader_prices ; tout autre utilisateur est refusé.
create or replace function app.require_reader() returns text
language plpgsql stable security definer set search_path = '' as $$
declare v_prices boolean;
begin
  if coalesce(app.is_ops(), false) then return 'admin'; end if;
  select see_prices into v_prices from public.back_office_readers where user_id = auth.uid();
  if not found then raise exception 'Réservé aux administrateurs et aux lecteurs' using errcode = '42501'; end if;
  return case when v_prices then 'reader_prices' else 'reader' end;
end $$;

-- ------------------------------------------------------------ ce qu'un lecteur ne voit pas
-- Retire les champs sensibles à tous les niveaux d'une réponse. Listes et objets de personnes : vidés, pas retirés,
-- pour que la page garde la même forme. Un administrateur reçoit la réponse telle quelle.
create or replace function app.reader_filter(p_role text, j jsonb) returns jsonb
language plpgsql immutable set search_path = '' as $$
declare r jsonb; k text; v jsonb;
  c_hidden constant text[] := array[
    -- acheteurs et plateformes clientes
    'buyer_company', 'buyer_vat', 'buyer_name', 'buyer_email', 'buyer_phone', 'delivery', 'billing', 'transport',
    'company', 'vat_number', 'vat_checked', 'client', 'customer_reference', 'payment_ref', 'credit_used_by',
    -- coordonnées des personnes, chez l'acheteur comme chez le fournisseur
    'contact', 'email', 'phone', 'wechat', 'wecom', 'openid', 'registered_by', 'profile_editor',
    -- notes internes, motifs, messages et auteurs des décisions
    'message', 'notes', 'note', 'admin_note', 'buyer_note', 'reason', 'reject_reason', 'rejected_reason', 'labs', 'error',
    'by', 'decided_by', 'validated_by', 'updated_by', 'public_page_by', 'consent_by', 'token_hash'];
  c_prices constant text[] := array['unit_price', 'new_unit_price', 'supplier_unit_price', 'unit_price_eur', 'net', 'price',
    'target_price', 'margin', 'amount_ht', 'amount_ttc', 'revenue_usd'];
begin
  if p_role = 'admin' or j is null then return j; end if;
  if jsonb_typeof(j) = 'array' then
    return (select coalesce(jsonb_agg(app.reader_filter(p_role, e) order by n), '[]'::jsonb)
              from jsonb_array_elements(j) with ordinality t(e, n));
  end if;
  if jsonb_typeof(j) <> 'object' then return j; end if;
  r := '{}'::jsonb;
  for k, v in select * from jsonb_each(j) loop
    if k = any (c_hidden) then continue; end if;
    if k in ('contacts', 'identities') and jsonb_typeof(v) = 'array' then v := '[]'::jsonb; end if;
    if p_role <> 'reader_prices' then
      if k = any (c_prices) then continue; end if;
      -- « total » : montant d'une demande d'achat, mais nombre de lignes dans la liste des offres.
      if k = 'total' and j ? 'unit_price' then continue; end if;
      if k = 'breaks' then v := '[]'::jsonb; end if;
    end if;
    r := r || jsonb_build_object(k, app.reader_filter(p_role, v));
  end loop;
  return r;
end $$;

-- ------------------------------------------------------------ ouverture d'une lecture aux lecteurs
-- public.<fn> devient une enveloppe : contrôle du rôle, puis filtre. Le corps d'origine, sans son contrôle, passe dans
-- app.<fn>, que personne ne peut appeler directement. Sans effet si l'enveloppe est déjà en place ; à relancer après
-- une migration qui réécrit public.<fn>. Outil de migration : aucun rôle de l'API ne peut l'exécuter.
create or replace function app.open_to_readers(p_fn text) returns void
language plpgsql set search_path = '' as $do$
declare f record; v_def text; v_gate constant text := 'perform app.require_admin();';
begin
  select p.oid, p.prosrc, pg_get_function_arguments(p.oid) as args, pg_get_function_identity_arguments(p.oid) as ident, p.provolatile::text as vol,
         coalesce((select string_agg('$' || i, ', ') from generate_series(1, p.pronargs) i), '') as pass
    into strict f
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = p_fn;
  if position('app.reader_filter(' in f.prosrc) > 0 then return; end if;
  if f.vol <> 's' then raise exception 'public.% n''est pas une lecture (stable)', p_fn; end if;
  if (length(f.prosrc) - length(replace(f.prosrc, v_gate, ''))) <> length(v_gate) then
    raise exception 'public.% : contrôle administrateur introuvable', p_fn;
  end if;
  v_def := replace(pg_get_functiondef(f.oid), v_gate, '');
  v_def := replace(v_def, 'FUNCTION public.' || p_fn || '(', 'FUNCTION app.' || p_fn || '(');
  execute v_def;
  execute format('revoke execute on function app.%I(%s) from public, anon, authenticated', p_fn, f.ident);
  execute format($f$create or replace function public.%I(%s) returns jsonb language plpgsql stable security definer set search_path = '' as $w$
declare v_role text := app.require_reader();
begin return app.reader_filter(v_role, app.%I(%s)); end $w$ $f$, p_fn, f.args, p_fn, f.pass);
end $do$;

select app.open_to_readers(fn) from unnest(array[
  'admin_dashboard', 'admin_suppliers', 'admin_supplier', 'admin_supplier_signup', 'admin_supplier_profile',
  'admin_seller_addresses', 'admin_stock_summary', 'admin_lots', 'admin_lot_history', 'admin_offer_validity',
  'admin_requests', 'admin_rfq_list', 'admin_sourcing_list', 'admin_sourcing_volunteers',
  'admin_manufacturers', 'admin_manufacturer',
  'admin_supplier_score', 'admin_offer_views', 'admin_supplier_data_quality']) fn;

-- Identité et rôle, lus par la page (affichage) et par la fonction Edge (refus de toute écriture à un lecteur).
create or replace function public.admin_me()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_role text := app.require_reader();
begin
  return jsonb_build_object(
    'email', coalesce((select email from auth.users where id = auth.uid()), auth.uid()::text),
    'display_name', coalesce((select display_name from public.members where user_id = auth.uid()),
                             (select display_name from public.back_office_readers where user_id = auth.uid())),
    'role', case when v_role = 'admin' then 'admin' else 'reader' end,
    'see_prices', v_role <> 'reader');
end $$;

revoke execute on function app.require_reader(), app.reader_filter(text, jsonb), app.open_to_readers(text) from public, anon, authenticated;
