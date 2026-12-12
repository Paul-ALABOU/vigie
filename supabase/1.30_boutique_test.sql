-- VIGIE 1.30 : Boutique avec tous les produits (formule 5 000 F) + compte test de Paul
--  * Demande de Paul (12 déc. 2026, 22 h 19) : la Boutique montre aussi les produits de la boutique qui ne sont pas
--    dans le catalogue. Les photos de ces produits ne sont signées pour Cloudinary que si le catalogue a l'onglet
--    Boutique (payé, formule la plus haute, valable) : c'est le serveur qui décide (vg_catalogue_boutique).
--  * Demande de Paul (22 h 01, confirmée 22 h 19) : « Boutique de PAUL » (VG-00001) est son compte test. Il peut
--    débloquer n'importe quelle formule sans Wave, avec un mot de passe qu'il choisit lui-même dans l'appli.
--    Le mot de passe est haché sur le serveur (bcrypt), jamais gardé en clair ; 5 erreurs = 15 minutes de blocage.
--    Seuls les comptes inscrits dans prive.comptes_test ont ce droit (ici VG-00001, rien d'autre).
--    Un catalogue débloqué ainsi garde 0 F encaissé (les chiffres du back office ne bougent pas) et porte test_formule.

create extension if not exists pgcrypto with schema extensions;

-- 1) photos des produits hors catalogue : seulement pour un catalogue qui a l'onglet Boutique
create or replace function public.vg_catalogue_boutique(p_compte uuid, p_id text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.catalogues c where c.id = p_id and c.compte = p_compte and prive.cat_boutique(c))
$$;
revoke all on function public.vg_catalogue_boutique(uuid, text) from public, anon, authenticated;
grant execute on function public.vg_catalogue_boutique(uuid, text) to service_role;

-- 2) compte test
create table if not exists prive.comptes_test (
  compte uuid primary key,
  mdp text,                          -- hachage bcrypt du mot de passe choisi par le titulaire
  echecs int not null default 0,
  bloque_jusqu timestamptz,
  mdp_le timestamptz,
  cree_le timestamptz not null default now()
);
revoke all on prive.comptes_test from public, anon, authenticated;
insert into prive.comptes_test(compte) select compte from prive.acces where serie = 'VG-00001' on conflict do nothing;

alter table public.catalogues add column if not exists test_formule smallint;

-- un catalogue débloqué par le compte test reste « payé » s'il est recalculé (devis) sans changer de pages
create or replace function public.vg_catalogue_devis(p_compte uuid, p_id text, p_pages int, p_titre text)
returns json language plpgsql security definer set search_path = public as $$
declare c public.catalogues; pr int; t text; b text; du int;
begin
  if p_id !~ '^[a-z0-9]{12}$' or p_pages is null or p_pages < 1 then return json_build_object('err', 'donnees'); end if;
  pr := prive.prix(p_pages);
  if pr is null then return json_build_object('err', 'pages'); end if;
  p_titre := nullif(left(regexp_replace(trim(coalesce(p_titre, '')), '[\r\n<>]', ' ', 'g'), 40), '');
  select * into c from public.catalogues where id = p_id for update;
  if found and c.compte <> p_compte then return json_build_object('err', 'identifiant'); end if;
  if not found then
    select tel into t from prive.acces where compte = p_compte;
    if t is null then return json_build_object('err', 'compte'); end if;
    if (select count(*) from public.catalogues where compte = p_compte and cree_le > now() - interval '1 day')
       >= coalesce((select valeur::int from prive.reglages where cle = 'catalogues_par_jour'), 30) then
      return json_build_object('err', 'limite');
    end if;
    select boutique into b from public.comptes where id = p_compte;
    insert into public.catalogues(id, compte, tel, boutique, titre, pages, prix, statut, pages_ok)
      values (p_id, p_compte, t, left(b, 80), p_titre, p_pages, pr,
              case when pr = 0 then 'gratuit' else 'a_payer' end, case when pr = 0 then p_pages else 0 end)
      returning * into c;
  elsif c.bloque then return json_build_object('err', 'bloque');
  elsif c.statut = 'declare' and p_pages <= c.pages then
    update public.catalogues set titre = coalesce(p_titre, titre), maj_le = now() where id = p_id returning * into c;
  elsif p_pages <= c.pages_ok then
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, prix = 0, wave_ref = null, motif = case when test_formule is not null then motif end,
      statut = case when montant_paye > 0 or test_formule > 1 then 'paye' else 'gratuit' end, maj_le = now() where id = p_id returning * into c;
  elsif c.statut = 'declare' then
    return json_build_object('err', 'en_attente', 'etat', prive.etat(c));
  else
    du := pr - c.montant_paye;
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, prix = greatest(du, 0),
      statut = case when du <= 0 then (case when c.montant_paye > 0 then 'paye' else 'gratuit' end) else 'a_payer' end,
      pages_ok = case when du <= 0 then p_pages else pages_ok end, wave_ref = null, motif = null, test_formule = null, maj_le = now()
     where id = p_id returning * into c;
  end if;
  return prive.etat(c);
end $$;

-- état du compte test pour l'appli : {test:false} pour toutes les autres boutiques
create or replace function public.vg_test_info(p_compte uuid)
returns json language sql stable security definer set search_path = public as $$
  select coalesce((select json_build_object('test', true, 'mdp', t.mdp is not null,
                                            'bloque', case when t.bloque_jusqu > now() then t.bloque_jusqu end)
                     from prive.comptes_test t where t.compte = p_compte),
                  json_build_object('test', false))
$$;

-- choisir le mot de passe (la première fois), ou le changer en donnant l'ancien
create or replace function public.vg_test_mdp(p_compte uuid, p_ancien text, p_mdp text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare t prive.comptes_test;
begin
  select * into t from prive.comptes_test where compte = p_compte for update;
  if not found then return json_build_object('err', 'pas_test'); end if;
  if t.bloque_jusqu > now() then return json_build_object('err', 'bloque', 'jusqu', t.bloque_jusqu); end if;
  if p_mdp is null or length(p_mdp) < 8 or length(p_mdp) > 72 then return json_build_object('err', 'court'); end if;
  if t.mdp is not null and (p_ancien is null or extensions.crypt(p_ancien, t.mdp) <> t.mdp) then
    update prive.comptes_test set echecs = echecs + 1,
      bloque_jusqu = case when echecs + 1 >= 5 then now() + interval '15 minutes' end where compte = p_compte;
    return json_build_object('err', 'mdp');
  end if;
  update prive.comptes_test set mdp = extensions.crypt(p_mdp, extensions.gen_salt('bf', 10)), mdp_le = now(),
    echecs = 0, bloque_jusqu = null where compte = p_compte;
  return json_build_object('ok', true);
end $$;

-- débloquer un catalogue du compte test avec la formule choisie (jamais une formule plus petite que ses pages)
create or replace function public.vg_test_formule(p_compte uuid, p_id text, p_mdp text, p_formule int)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare t prive.comptes_test; c public.catalogues; tar jsonb; n int; k0 int; bas int; haut int; px int;
begin
  select * into t from prive.comptes_test where compte = p_compte for update;
  if not found then return json_build_object('err', 'pas_test'); end if;
  if t.bloque_jusqu > now() then return json_build_object('err', 'bloque', 'jusqu', t.bloque_jusqu); end if;
  if t.mdp is null then return json_build_object('err', 'sans_mdp'); end if;
  if p_mdp is null or extensions.crypt(p_mdp, t.mdp) <> t.mdp then
    update prive.comptes_test set echecs = echecs + 1,
      bloque_jusqu = case when echecs + 1 >= 5 then now() + interval '15 minutes' end where compte = p_compte;
    return json_build_object('err', 'mdp', 'reste', greatest(0, 4 - t.echecs));
  end if;
  update prive.comptes_test set echecs = 0, bloque_jusqu = null where compte = p_compte;
  if p_id is null or p_id !~ '^[a-z0-9]{12}$' then return json_build_object('err', 'donnees'); end if;
  select * into c from public.catalogues where id = p_id and compte = p_compte for update;
  if not found then return json_build_object('err', 'catalogue'); end if;
  if c.bloque then return json_build_object('err', 'bloque_cat'); end if;
  if prive.cat_etat(c) <> 'valable' then return json_build_object('err', 'expire', 'etat', prive.etat(c)); end if;
  select valeur::jsonb into tar from prive.reglages where cle = 'tarifs';
  n := jsonb_array_length(tar);
  if p_formule is null or p_formule < 1 or p_formule > n then return json_build_object('err', 'formule'); end if;
  -- formule correspondant aux pages du catalogue : on ne descend jamais en dessous
  select min(i) into k0 from generate_series(1, n) i where c.pages <= (tar -> (i - 1) ->> 0)::int;
  if k0 is null or p_formule < k0 then return json_build_object('err', 'formule_petite', 'min', k0); end if;
  haut := (tar -> (p_formule - 1) ->> 0)::int;
  bas := case when p_formule = 1 then 1 else (tar -> (p_formule - 2) ->> 0)::int + 1 end;
  px := (tar -> (p_formule - 1) ->> 1)::int;
  update public.catalogues set
    test_formule = p_formule, prix = 0, wave_ref = null,
    statut = case when p_formule = 1 then 'gratuit' else 'paye' end,
    pages_ok = greatest(c.pages, case when p_formule = 1 then least(c.pages, haut) else bas end),
    paye_le = case when p_formule = 1 then paye_le else coalesce(paye_le, now()) end,
    motif = 'Compte test · formule ' || p_formule || ' (' || case when px = 0 then 'gratuite' else px || ' F' end || ')',
    maj_le = now()
   where id = p_id returning * into c;
  return prive.etat(c);
end $$;

do $$ declare f text; begin
  foreach f in array array['vg_test_info(uuid)', 'vg_test_mdp(uuid,text,text)', 'vg_test_formule(uuid,text,text,int)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
    execute format('grant execute on function public.%s to service_role', f);
  end loop;
end $$;
