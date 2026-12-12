-- VIGIE 1.29 : vue « Boutique » de la visionneuse réservée à la formule la plus haute (5 000 F)
--  * Demande de Paul (12 déc. 2026, 21 h 57) : le bouton Boutique n'apparaît que si le vendeur a acheté
--    la formule 5 000 F ; même validité que le catalogue (30 jours, verrouillé 3 jours, puis supprimé).
--  * C'est le serveur qui décide (catalogue_info.boutique_ok), jamais le fichier du catalogue :
--    payé et confirmé au back office, pages débloquées dans la dernière tranche des tarifs, encore valable, non bloqué.

create or replace function prive.cat_boutique(c public.catalogues) returns boolean
language sql stable set search_path = public as $$
  with t as (select valeur::jsonb j from prive.reglages where cle = 'tarifs')
  select coalesce((select c.statut = 'paye' and not c.bloque and prive.cat_etat(c) = 'valable'
                          and jsonb_array_length(t.j) >= 2
                          and c.pages_ok > (t.j -> (jsonb_array_length(t.j) - 2) ->> 0)::int
                     from t), false)
$$;
revoke all on function prive.cat_boutique(public.catalogues) from public, anon, authenticated;

drop function if exists public.catalogue_info(text);
create or replace function public.catalogue_info(p_id text)
returns table(tel text, boutique text, bloque boolean, verifie boolean, serie text, pages_max int,
              validite text, fin timestamptz, suppr timestamptz, boutique_ok boolean)
language sql stable security definer set search_path = public as $$
  select c.tel, c.boutique, c.bloque, coalesce(a.tel_verifie and a.tel = c.tel, false), c.serie, c.pages_ok + 4,
         prive.cat_etat(c), prive.cat_fin(c), prive.cat_suppr(c), prive.cat_boutique(c)
  from public.catalogues c left join prive.acces a on a.compte = c.compte
  where c.id = p_id and p_id ~ '^[a-z0-9]{12}$'
$$;
revoke all on function public.catalogue_info(text) from public;
grant execute on function public.catalogue_info(text) to anon, authenticated;
