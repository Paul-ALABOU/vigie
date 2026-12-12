-- VIGIE 1.30 : statut de chaque compte client (Actif, Inactif, Testeur)
--  * Demande de Paul (12 déc. 2026, 22 h 46) : dans la liste des clients du back office, un statut devant chaque
--    compte, que seul le chef d'agence peut changer. Actif = client normal (par défaut). Testeur = accès à toutes
--    les formules de catalogue sans payer. Inactif = boutique suspendue.
--  * Testeur : remplace l'inscription « à la main » de VG-00001. Le bouton « Formule (test) » de l'appli (avec le
--    mot de passe choisi par le titulaire) n'existe que pour un compte Testeur. Quand un compte quitte ce statut,
--    ses catalogues débloqués en test (0 F payé) reviennent à leur formule normale.
--  * Inactif : connexion refusée sur un nouvel appareil comme sur un ancien (sessions coupées), envoi de données
--    et de photos refusé, catalogues en ligne affichés comme bloqués, aucun nouveau catalogue. Rien n'est effacé :
--    revenir à Actif rend tout. Le client peut encore écrire au service client.
--  * Chaque changement est gardé (qui, quand, ancien et nouveau statut, motif) et noté dans le journal.

create table if not exists prive.statuts (
  compte uuid primary key references auth.users(id) on delete cascade,
  statut text not null default 'actif' check (statut in ('actif', 'inactif', 'testeur')),
  maj_le timestamptz not null default now(),
  maj_par uuid
);
create table if not exists prive.statuts_hist (
  id bigint generated always as identity primary key,
  compte uuid not null,
  ancien text not null,
  nouveau text not null,
  motif text,
  par uuid,
  par_nom text,
  le timestamptz not null default now()
);
create index if not exists statuts_hist_le on prive.statuts_hist (le desc);
revoke all on prive.statuts, prive.statuts_hist from public, anon, authenticated;

create or replace function prive.statut_de(p_compte uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select statut from prive.statuts where compte = p_compte), 'actif')
$$;

-- utilisé par les règles d'accès aux tables : le compte connecté peut-il écrire ?
create or replace function public.vg_compte_actif()
returns boolean language sql stable security definer set search_path = public as $$
  select auth.uid() is null or prive.statut_de(auth.uid()) <> 'inactif'
$$;
revoke all on function public.vg_compte_actif() from public, anon;
grant execute on function public.vg_compte_actif() to authenticated;

-- pour les fonctions du serveur (connexion, catalogues)
create or replace function public.vg_statut(p_compte uuid)
returns text language sql stable security definer set search_path = public as $$ select prive.statut_de(p_compte) $$;
revoke all on function public.vg_statut(uuid) from public, anon, authenticated;
grant execute on function public.vg_statut(uuid) to service_role;

-- un compte Inactif n'écrit plus rien (il peut encore lire ses données)
do $$ declare t text; begin
  foreach t in array array['comptes', 'donnees'] loop
    execute format('drop policy if exists %I on public.%I', t || '_inactif_ajout', t);
    execute format('drop policy if exists %I on public.%I', t || '_inactif_modif', t);
    execute format('create policy %I on public.%I as restrictive for insert to authenticated with check (public.vg_compte_actif())', t || '_inactif_ajout', t);
    execute format('create policy %I on public.%I as restrictive for update to authenticated using (public.vg_compte_actif()) with check (public.vg_compte_actif())', t || '_inactif_modif', t);
  end loop;
end $$;
do $$ begin
  if to_regclass('storage.objects') is not null then
    execute 'drop policy if exists photos_inactif on storage.objects';
    execute 'create policy photos_inactif on storage.objects as restrictive for insert to authenticated with check (bucket_id <> ''photos'' or public.vg_compte_actif())';
  end if;
end $$;

-- catalogues en ligne d'un compte Inactif : affichés comme bloqués
create or replace function public.catalogue_info(p_id text)
returns table(tel text, boutique text, bloque boolean, verifie boolean, serie text, pages_max integer, validite text,
              fin timestamptz, suppr timestamptz, boutique_ok boolean)
language sql stable security definer set search_path = public as $$
  select c.tel, c.boutique, c.bloque or prive.statut_de(c.compte) = 'inactif', coalesce(a.tel_verifie and a.tel = c.tel, false),
         c.serie, c.pages_ok + 4, prive.cat_etat(c), prive.cat_fin(c), prive.cat_suppr(c),
         prive.cat_boutique(c) and prive.statut_de(c.compte) <> 'inactif'
  from public.catalogues c left join prive.acces a on a.compte = c.compte
  where c.id = p_id and p_id ~ '^[a-z0-9]{12}$'
$$;

-- Testeur : seuls les comptes de ce statut ont le bouton « Formule (test) »
create or replace function public.vg_test_info(p_compte uuid)
returns json language sql stable security definer set search_path = public as $$
  select case when prive.statut_de(p_compte) = 'testeur' then
           coalesce((select json_build_object('test', true, 'mdp', t.mdp is not null,
                                              'bloque', case when t.bloque_jusqu > now() then t.bloque_jusqu end)
                       from prive.comptes_test t where t.compte = p_compte),
                    json_build_object('test', true, 'mdp', false))
         else json_build_object('test', false) end
$$;

-- vg_test_mdp et vg_test_formule (1.30_boutique_test) lisent prive.comptes_test : on garde cette table comme
-- « coffre » du mot de passe, et la ligne n'existe que pour un compte Testeur (créée et retirée ci-dessous).
create or replace function prive.statut_appliquer(p_compte uuid, p_ancien text, p_nouveau text)
returns void language plpgsql security definer set search_path = public, prive as $$
declare tar jsonb; gmax int;
begin
  if p_nouveau = 'testeur' then
    insert into prive.comptes_test(compte) values (p_compte) on conflict do nothing;
  elsif p_ancien = 'testeur' then
    delete from prive.comptes_test where compte = p_compte;   -- le mot de passe test est oublié
    select valeur::jsonb into tar from prive.reglages where cle = 'tarifs';
    gmax := coalesce((select (e ->> 0)::int from jsonb_array_elements(tar) e where (e ->> 1)::int = 0
                      order by (e ->> 0)::int desc limit 1), 0);
    update public.catalogues set test_formule = null, wave_ref = null,
      motif = 'Fin du statut Testeur',
      pages_ok = case when pages <= gmax then pages else 0 end, paye_le = null,
      prix = case when pages <= gmax then 0 else coalesce(prive.prix(pages), 0) end,
      statut = case when pages <= gmax then 'gratuit' else 'a_payer' end,
      maj_le = now()
     where compte = p_compte and test_formule is not null and coalesce(montant_paye, 0) = 0;
  end if;
  if p_nouveau = 'inactif' then
    -- couper les sessions ouvertes : l'appli devra se reconnecter, ce qui sera refusé
    begin
      execute 'delete from auth.sessions where user_id = $1' using p_compte;
    exception when undefined_table or insufficient_privilege then null;
    end;
  end if;
end $$;

-- back office : statut de chaque compte (tous les niveaux le voient)
create or replace function public.admin_statuts()
returns table(compte uuid, statut text, maj_le timestamptz, par text)
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_exiger(1);
  return query select s.compte, s.statut, s.maj_le, coalesce(m.nom, u.email::text)
    from prive.statuts s left join public.admins m on m.id = s.maj_par left join auth.users u on u.id = s.maj_par;
end $$;

-- back office : changer le statut (chef d'agence seulement)
create or replace function public.admin_statut_changer(p_compte uuid, p_statut text, p_motif text default null)
returns json language plpgsql security definer set search_path = public as $$
declare a text; s text;
begin
  perform public.admin_exiger(3);
  if p_statut is null or p_statut not in ('actif', 'inactif', 'testeur') then
    raise exception 'statut' using errcode = '22023';
  end if;
  select serie into s from prive.acces where compte = p_compte;
  if s is null then raise exception 'compte' using errcode = '22023'; end if;
  a := prive.statut_de(p_compte);
  if a = p_statut then return json_build_object('statut', a, 'change', false); end if;
  p_motif := nullif(left(regexp_replace(trim(coalesce(p_motif, '')), '[[:cntrl:]<>]', ' ', 'g'), 200), '');
  insert into prive.statuts(compte, statut, maj_le, maj_par) values (p_compte, p_statut, now(), auth.uid())
    on conflict (compte) do update set statut = excluded.statut, maj_le = now(), maj_par = auth.uid();
  insert into prive.statuts_hist(compte, ancien, nouveau, motif, par, par_nom)
    select p_compte, a, p_statut, p_motif, auth.uid(), coalesce(m.nom, u.email::text)
      from (select 1) x left join public.admins m on m.id = auth.uid() left join auth.users u on u.id = auth.uid();
  perform prive.statut_appliquer(p_compte, a, p_statut);
  perform public.admin_noter('statut_' || p_statut, s);
  return json_build_object('statut', p_statut, 'change', true, 'ancien', a);
end $$;

-- back office : historique des changements de statut (manager et chef d'agence)
create or replace function public.admin_statuts_hist(p_compte uuid default null)
returns table(le timestamptz, client text, boutique text, ancien text, nouveau text, motif text, par text)
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_exiger(2);
  return query select h.le, a.serie, co.boutique, h.ancien, h.nouveau, h.motif, h.par_nom
    from prive.statuts_hist h left join prive.acces a on a.compte = h.compte left join public.comptes co on co.id = h.compte
   where p_compte is null or h.compte = p_compte
   order by h.le desc limit 200;
end $$;

do $$ declare f text; begin
  foreach f in array array['admin_statuts()', 'admin_statut_changer(uuid,text,text)', 'admin_statuts_hist(uuid)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
revoke all on function prive.statut_de(uuid), prive.statut_appliquer(uuid, text, text) from public, anon, authenticated;

-- le compte test de Paul (VG-00001, inscrit par 1.30_boutique_test) devient Testeur
insert into prive.statuts(compte, statut)
  select compte, 'testeur' from prive.comptes_test on conflict (compte) do nothing;
insert into prive.statuts_hist(compte, ancien, nouveau, motif, par_nom)
  select t.compte, 'actif', 'testeur', 'Compte test de Paul (1.30)', 'VIGIE'
    from prive.comptes_test t where not exists (select 1 from prive.statuts_hist h where h.compte = t.compte);
