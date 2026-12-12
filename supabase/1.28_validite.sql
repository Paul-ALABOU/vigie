-- VIGIE 1.28 : durée de vie des catalogues (règle de Paul, 12 déc. 2026)
--  * Un catalogue est valable 30 jours ; ensuite il est verrouillé 3 jours ; puis il est supprimé.
--  * Le départ est la création du catalogue, ou la confirmation du paiement pour un catalogue payant.
--  * Verrouillé : le client ne peut plus le feuilleter ni commander (le lecteur propose de demander le nouveau
--    catalogue au vendeur) ; le vendeur ne peut plus le partager ni y envoyer de pages, seulement en faire une
--    nouvelle version.
--  * Supprimé : plus visible pour personne ; ses pages en ligne sont effacées dès que les clés Cloudinary sont posées.
--    La ligne reste au back office (numéro, montant payé) pour la comptabilité, marquée « supprimé ».
--  * Un catalogue dont le paiement est déclaré et pas encore confirmé n'est jamais supprimé avant la décision du chef.
--  * Durées réglables : prive.reglages « validite_jours » (30) et « verrou_jours » (3).

insert into prive.reglages values ('validite_jours', '30') on conflict do nothing;
insert into prive.reglages values ('verrou_jours', '3') on conflict do nothing;
alter table public.catalogues add column if not exists supprime_le timestamptz;

create or replace function prive.cat_fin(c public.catalogues) returns timestamptz
language sql stable set search_path = public as $$
  select coalesce(c.paye_le, c.cree_le)
       + make_interval(days => coalesce((select valeur::int from prive.reglages where cle = 'validite_jours'), 30))
$$;
create or replace function prive.cat_suppr(c public.catalogues) returns timestamptz
language sql stable set search_path = public as $$
  select prive.cat_fin(c) + make_interval(days => coalesce((select valeur::int from prive.reglages where cle = 'verrou_jours'), 3))
$$;
create or replace function prive.cat_etat(c public.catalogues) returns text
language sql stable set search_path = public as $$
  select case
    when c.supprime_le is not null then 'supprime'
    when now() >= prive.cat_suppr(c) and c.statut <> 'declare' then 'supprime'
    when now() >= prive.cat_fin(c) then 'verrouille'
    else 'valable' end
$$;

-- état envoyé à l'appli du vendeur : + validité
create or replace function prive.etat(c public.catalogues) returns json
language sql stable set search_path = public as $$
  select json_build_object('id', c.id, 'serie', c.serie, 'titre', c.titre, 'pages', c.pages, 'pages_ok', c.pages_ok,
    'prix', c.prix, 'statut', c.statut, 'motif', c.motif, 'wave_ref', c.wave_ref,
    'wave', case when c.statut in ('a_payer', 'declare', 'refuse') then (select valeur from prive.reglages where cle = 'wave_numero') end,
    'tarifs', (select valeur::json from prive.reglages where cle = 'tarifs'),
    'validite', prive.cat_etat(c), 'fin', prive.cat_fin(c), 'suppr', prive.cat_suppr(c))
$$;

-- lecteur public : + validité (le lecteur verrouille ou efface selon l'heure du serveur)
drop function if exists public.catalogue_info(text);
create or replace function public.catalogue_info(p_id text)
returns table(tel text, boutique text, bloque boolean, verifie boolean, serie text, pages_max int,
              validite text, fin timestamptz, suppr timestamptz)
language sql stable security definer set search_path = public as $$
  select c.tel, c.boutique, c.bloque, coalesce(a.tel_verifie and a.tel = c.tel, false), c.serie, c.pages_ok + 4,
         prive.cat_etat(c), prive.cat_fin(c), prive.cat_suppr(c)
  from public.catalogues c left join prive.acces a on a.compte = c.compte
  where c.id = p_id and p_id ~ '^[a-z0-9]{12}$'
$$;
revoke all on function public.catalogue_info(text) from public;
grant execute on function public.catalogue_info(text) to anon, authenticated;

-- plus aucun envoi de pages vers un catalogue verrouillé ou supprimé
create or replace function public.vg_catalogue_signable(p_compte uuid, p_id text, p_total int)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.catalogues c where c.id = p_id and c.compte = p_compte and not c.bloque
                  and p_total between 1 and c.pages_ok + 4 and prive.cat_etat(c) = 'valable')
$$;
revoke all on function public.vg_catalogue_signable(uuid, text, int) from public, anon, authenticated;
grant execute on function public.vg_catalogue_signable(uuid, text, int) to service_role;

-- rouvrir un catalogue verrouillé ou supprimé : refusé (le vendeur en fait une nouvelle version)
create or replace function public.vg_catalogue_devis(p_compte uuid, p_id text, p_pages int, p_titre text, p_disposition int)
returns json language plpgsql security definer set search_path = public as $$
declare d smallint; o uuid; neuf boolean; r json; c0 public.catalogues;
begin
  if p_disposition is null or p_disposition not in (1, 2, 4) or p_id is null or p_id !~ '^[a-z0-9]{12}$' then
    return json_build_object('err', 'donnees');
  end if;
  perform pg_advisory_xact_lock(hashtext('vigie_cat_' || p_id));
  select * into c0 from public.catalogues where id = p_id;
  neuf := not found;
  d := c0.disposition; o := c0.compte;
  if not neuf and o <> p_compte then return json_build_object('err', 'identifiant'); end if;
  if not neuf and prive.cat_etat(c0) <> 'valable' then
    return json_build_object('err', 'expire', 'etat', prive.etat(c0));
  end if;
  if not neuf and d is not null and d <> p_disposition then
    return json_build_object('err', 'disposition', 'etat',
      (select (prive.etat(c)::jsonb || jsonb_build_object('disposition', c.disposition))::json
         from public.catalogues c where c.id = p_id and c.compte = p_compte));
  end if;
  r := public.vg_catalogue_devis(p_compte, p_id, p_pages, p_titre);   -- contrôles du propriétaire, prix et limites
  if r->>'err' is not null then return r; end if;
  if neuf or d is null then
    update public.catalogues set disposition = p_disposition where id = p_id and compte = p_compte;
  end if;
  return (r::jsonb || jsonb_build_object('disposition', p_disposition))::json;
end $$;
revoke all on function public.vg_catalogue_devis(uuid, text, int, text, int) from public, anon, authenticated;
grant execute on function public.vg_catalogue_devis(uuid, text, int, text, int) to service_role;

-- marquer supprimé (appelé par la fonction serveur, qui efface ensuite les pages en ligne)
create or replace function public.vg_catalogue_supprimer(p_compte uuid, p_id text)
returns boolean language plpgsql security definer set search_path = public as $$
declare c public.catalogues;
begin
  select * into c from public.catalogues where id = p_id and compte = p_compte for update;
  if not found or prive.cat_etat(c) <> 'supprime' then return false; end if;
  if c.supprime_le is null then update public.catalogues set supprime_le = now(), maj_le = now() where id = c.id; end if;
  return true;
end $$;
revoke all on function public.vg_catalogue_supprimer(uuid, text) from public, anon, authenticated;
grant execute on function public.vg_catalogue_supprimer(uuid, text) to service_role;

-- back office : + validité
drop function if exists public.admin_catalogues(text, text);
create or replace function public.admin_catalogues(p_statut text default null, p_q text default '')
returns table(serie text, id text, titre text, boutique text, tel text, client text, pages int, pages_ok int, prix int,
              montant_paye int, statut text, wave_ref text, motif text, cree_le timestamptz, declare_le timestamptz,
              paye_le timestamptz, paye_par text, disposition smallint, activite text,
              validite text, fin timestamptz, suppr timestamptz)
language plpgsql stable security definer set search_path = public as $$
declare q text := lower(trim(coalesce(p_q, '')));
begin
  perform public.admin_exiger(1);
  return query select c.serie, c.id, c.titre, c.boutique, c.tel, a.serie, c.pages, c.pages_ok, c.prix, c.montant_paye,
      c.statut, c.wave_ref, c.motif, c.cree_le, c.declare_le, c.paye_le, coalesce(m.nom, u.email::text), c.disposition, co.activite,
      prive.cat_etat(c), prive.cat_fin(c), prive.cat_suppr(c)
    from public.catalogues c left join prive.acces a on a.compte = c.compte left join public.comptes co on co.id = c.compte
      left join public.admins m on m.id = c.paye_par left join auth.users u on u.id = c.paye_par
    where (p_statut is null or c.statut = p_statut)
      and (q = '' or lower(coalesce(c.boutique, '')) like '%' || q || '%' or c.tel like '%' || q || '%'
           or lower(c.serie) like '%' || q || '%' or lower(coalesce(a.serie, '')) like '%' || q || '%'
           or lower(coalesce(c.wave_ref, '')) like '%' || q || '%')
    order by (c.statut = 'declare') desc, c.declare_le desc nulls last, c.cree_le desc limit 300;
end $$;
revoke all on function public.admin_catalogues(text, text) from public, anon;
grant execute on function public.admin_catalogues(text, text) to authenticated;
