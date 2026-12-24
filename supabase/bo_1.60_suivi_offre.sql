-- Back office 1.60.0 (Paul, 24 déc. 14 h 11 et 14 h 32) : suivi de l'offre et offre d'une boutique.
-- Deux lectures seulement : rien n'est modifié, aucun message n'est envoyé. Mêmes droits que le reste du back office.
-- Les boutiques Testeur ne sont jamais dans les totaux.

create or replace function prive.hors_test(p_compte uuid) returns boolean language sql stable set search_path to 'public' as $f$
  select p_compte is not null and prive.statut_de(p_compte) <> 'testeur' and not exists (select 1 from prive.comptes_test t where t.compte = p_compte) $f$;

-- formule d'un catalogue débloqué : 1 Découverte, 2 Essentiel, 3 Pro
create or replace function prive.cat_formule(c public.catalogues) returns integer language sql stable set search_path to 'public' as $f$
  select case when c.gratuit or c.statut = 'gratuit' then 1 else greatest(prive.formule_rang(prive.prix_acquis(c)), 1) + 1 end $f$;

create or replace function public.admin_offre_suivi(p_du timestamptz default null) returns json
  language plpgsql stable security definer set search_path to 'public' as $f$
declare deb timestamptz; du timestamptz; r json;
begin
  perform public.admin_exiger(2);
  select valeur::timestamptz into deb from prive.reglages where cle = 'offre_le';
  du := greatest(coalesce(p_du, deb), deb);
  with k as (select i::int k, v nom from json_array_elements_text((select valeur::json from prive.reglages where cle = 'formules')) with ordinality t(v, i)),
  b as (select co.id from public.comptes co where prive.hors_test(co.id) and prive.statut_de(co.id) <> 'inactif'),
  f as (select b.id, (select max(prive.cat_formule(c)) from public.catalogues c where c.compte = b.id and prive.actif(c) and not c.bloque) k from b),
  p as (select * from prive.paiements where recu_le >= du and prive.hors_test(compte)),
  g as (select compte, min(pris_le) pris from prive.gratuits_pris where rendu_le is null and prive.hors_test(compte)
          and exists (select 1 from public.comptes co where co.id = compte) group by compte),
  a as (select g.compte, (select min(z.recu_le) from prive.paiements z where z.compte = g.compte and z.recu_le >= g.pris) le from g),
  m as (select c.* from public.catalogues c where c.en_ligne_le >= du and prive.hors_test(c.compte)),
  o as (select z.*, coalesce(z.compte, c.compte) cpt from prive.cat_commandes z left join public.catalogues c on c.id = z.catalogue where z.quand >= du),
  d as (select extract(epoch from recu_le - declare_le) / 60 mn from p where genre = 'wave' and declare_le is not null and recu_le >= declare_le),
  w as (select c.declare_le from public.catalogues c where c.statut = 'declare' and c.supprime_le is null and prive.hors_test(c.compte))
  select json_build_object(
    'offre_le', deb, 'du', du,
    'boutiques', (select count(*) from b), 'testeurs', (select count(*) from public.comptes co where not prive.hors_test(co.id)),
    'sans_catalogue', (select count(*) from f where f.k is null),
    'formules', (select json_agg(json_build_object('k', k.k, 'nom', k.nom, 'boutiques', (select count(*) from f where f.k = k.k),
        'paiements', (select count(*) from p where p.formule = k.k), 'encaisse', (select coalesce(sum(montant), 0) from p where p.formule = k.k)) order by k.k) from k),
    'paiements', (select count(*) from p), 'encaisse', (select coalesce(sum(montant), 0) from p),
    'packs', json_build_object('n', (select count(*) from p where mois = 3), 'encaisse', (select coalesce(sum(montant), 0) from p where mois = 3),
        'achats', (select count(*) from p where achat is distinct from 'difference')),
    'passages', json_build_object('gratuits', (select count(*) from a), 'achetes', (select count(*) from a where le is not null),
        'periode', (select count(*) from a where le >= du)),
    'renouvellements', json_build_object('n', (select count(*) from p where achat = 'renouvellement'), 'encaisse', (select coalesce(sum(montant), 0) from p where achat = 'renouvellement'),
        'reouvertures', (select count(*) from p where achat = 'reouverture'), 'differences', (select count(*) from p where achat = 'difference')),
    'en_ligne', json_build_object('catalogues', (select count(*) from m), 'boutiques', (select count(distinct compte) from m)),
    'commandes', json_build_object('n', (select count(*) from o where prive.hors_test(cpt)), 'boutiques', (select count(distinct cpt) from o where prive.hors_test(cpt))),
    'confirmation', json_build_object('n', (select count(*) from d), 'moyenne', (select round(avg(mn))::int from d), 'maxi', (select round(max(mn))::int from d),
        'attente', (select count(*) from w), 'plus_ancien', (select min(declare_le) from w))) into r;
  return r;
end $f$;

create or replace function public.admin_boutique_offre(p_compte uuid) returns json
  language plpgsql stable security definer set search_path to 'public' as $f$
declare c public.catalogues; niv int; test boolean; m0 timestamptz := date_trunc('month', now()); r json;
begin
  perform public.admin_exiger(1);
  niv := public.admin_niveau(); test := not prive.hors_test(p_compte);
  -- le catalogue qui compte : actif d'abord (plus grande formule, puis la fin la plus lointaine), sinon le dernier fini
  select x.* into c from public.catalogues x where x.compte = p_compte and x.supprime_le is null and x.pages_ok > 0 and prive.cat_etat(x) <> 'supprime'
    order by prive.actif(x) desc, case when prive.actif(x) then prive.cat_formule(x) end desc nulls last, prive.cat_fin(x) desc limit 1;
  select json_build_object('test', test,
    'catalogue', case when c.id is not null then json_build_object('serie', c.serie, 'k', prive.cat_formule(c),
        'nom', (select valeur::json from prive.reglages where cle = 'formules')->>(prive.cat_formule(c) - 1), 'etat', prive.cat_etat(c), 'suspendu', c.bloque,
        'attend', prive.cat_attend(c), 'fin', prive.cat_fin(c), 'limite', prive.cat_limite(c), 'suppr', prive.cat_suppr(c), 'jours', coalesce(c.duree_jours, 30)) end,
    'actifs', prive.actifs_n(p_compte, null), 'actifs_max', case when not test then prive.actifs_max(p_compte, null, 0) end,
    'bon', (select json_build_object('montant', o.montant, 'le', o.le, 'utilise_le', o.utilise_le, 'serie', o.utilise_serie) from prive.cat_offres o
             where o.compte = p_compte and o.genre = 'premier' and o.annule_le is null order by o.le desc limit 1),
    'commandes', case when exists (select 1 from public.catalogues x where x.compte = p_compte and x.en_ligne_le is not null)
                           or exists (select 1 from prive.cat_commandes z where z.compte = p_compte)
        then (select count(*) from prive.cat_commandes z left join public.catalogues x on x.id = z.catalogue where coalesce(z.compte, x.compte) = p_compte and z.quand >= m0) end,
    'achats', (select coalesce(json_agg(json_build_object('ref', case when niv >= 2 then q.ref end, 'serie', q.serie, 'le', q.recu_le, 'k', q.formule, 'mois', q.mois, 'achat', q.achat,
        'genre', q.genre, 'montant', case when niv >= 2 then q.montant end, 'ancien', q.recu_le < (select valeur::timestamptz from prive.reglages where cle = 'offre_le')) order by q.recu_le desc, q.id desc), '[]'::json)
        from (select * from prive.paiements where compte = p_compte order by recu_le desc, id desc limit 30) q)) into r;
  return r;
end $f$;

revoke all on function prive.hors_test(uuid), prive.cat_formule(public.catalogues) from public, anon, authenticated;
revoke all on function public.admin_offre_suivi(timestamptz), public.admin_boutique_offre(uuid) from public, anon, authenticated;
grant execute on function public.admin_offre_suivi(timestamptz), public.admin_boutique_offre(uuid) to authenticated;
