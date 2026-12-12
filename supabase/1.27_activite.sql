-- =====================================================================
-- VIGIE 1.27 — partie C : type d'activité de la boutique, mise en page du catalogue au back office,
--               tarifs à jour pour l'appli.
-- À exécuter après 1.27_changer_numero.sql et 1.27_disposition.sql.
--
--  * Le prix reste celui des tranches de pages (prive.prix, réglé au back office) : choix de Paul, 12 déc.
--  * Type d'activité de la boutique (public.comptes.activite) : liste fermée, vérifiée par la base ;
--    chaque boutique ne peut écrire que sa propre ligne (règles déjà en place sur public.comptes).
--  * Back office : la liste des catalogues donne la mise en page et le type de boutique, dès le niveau Agent.
-- =====================================================================

-- ---------- 1. Tarifs pour l'appli, avant tout devis (fonction serveur « catalogue », action tarifs) ----------
create or replace function public.vg_catalogue_tarifs()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('tarifs', (select valeur::json from prive.reglages where cle = 'tarifs'))
$$;
revoke all on function public.vg_catalogue_tarifs() from public, anon, authenticated;
grant execute on function public.vg_catalogue_tarifs() to service_role;

-- ---------- 2. Back office : tous les catalogues, avec mise en page et type de boutique ----------
-- Catalogues (tous niveaux, dès Agent) : avec la mise en page, pour les feuilleter depuis le back office.
drop function if exists public.admin_catalogues(text, text);
create or replace function public.admin_catalogues(p_statut text default null, p_q text default '')
returns table(serie text, id text, titre text, boutique text, tel text, client text, pages int, pages_ok int, prix int,
              montant_paye int, statut text, wave_ref text, motif text, cree_le timestamptz, declare_le timestamptz,
              paye_le timestamptz, paye_par text, disposition smallint, activite text)
language plpgsql stable security definer set search_path = public as $$
declare q text := lower(trim(coalesce(p_q, '')));
begin
  perform public.admin_exiger(1);
  return query select c.serie, c.id, c.titre, c.boutique, c.tel, a.serie, c.pages, c.pages_ok, c.prix, c.montant_paye,
      c.statut, c.wave_ref, c.motif, c.cree_le, c.declare_le, c.paye_le, coalesce(m.nom, u.email::text), c.disposition, co.activite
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

-- ---------- 3. Type d'activité de la boutique ----------
alter table public.comptes add column if not exists activite text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'comptes_activite_ck') then
    alter table public.comptes add constraint comptes_activite_ck check (activite is null or activite in
      ('vetements', 'cosmetiques', 'divers', 'restaurant', 'coiffure_h', 'coiffure_f',
       'couture_h', 'couture_f', 'couture_mixte', 'services'));
  end if;
end $$;
