-- =====================================================================
-- VIGIE 1.39b : gérer les catalogues d'une boutique depuis le back office (demande de Paul, 16 déc. 2026, 11 h 08)
--  * Supprimer un catalogue : il disparaît pour les clientes et dans l'appli du vendeur ; ses pages en ligne sont
--    effacées par la purge habituelle (fonction « catalogue »). La ligne reste au back office pour les comptes.
--    Si c'était son catalogue gratuit, le chef d'agence peut le lui rendre (elle pourra en créer un autre gratuit).
--  * Modifier : prolonger la validité (7 à 90 jours), mettre en pause ou remettre en ligne (rien n'est effacé).
--  * Ajouter : le back office ne fabrique pas le catalogue (les photos sont dans l'appli du vendeur). Il OFFRE un
--    montant, déduit tout seul de son prochain catalogue payant. Utile quand on supprime un catalogue déjà payé.
--  * Tout est réservé au chef d'agence (niveau 3) et noté dans le journal.
--  * L'argent offert n'est pas compté dans « Encaissé » (colonne offert).
-- =====================================================================

alter table public.catalogues add column if not exists prolonge_jours int not null default 0;
alter table public.catalogues add column if not exists offert int not null default 0;

-- validité : + jours ajoutés par le chef d'agence
create or replace function prive.cat_fin(c public.catalogues) returns timestamptz
language sql stable set search_path = public as $$
  select coalesce(c.paye_le, c.cree_le)
       + make_interval(days => coalesce((select valeur::int from prive.reglages where cle = 'validite_jours'), 30)
                               + coalesce(c.prolonge_jours, 0))
$$;

-- montants offerts par VIGIE, en attente du prochain catalogue payant de la boutique
create table if not exists prive.cat_offres (
  id bigserial primary key,
  compte uuid not null references auth.users(id) on delete cascade,
  montant int not null check (montant between 500 and 100000),
  motif text,
  par uuid,
  le timestamptz not null default now(),
  utilise_serie text,
  utilise_le timestamptz,
  annule_le timestamptz);
create index if not exists cat_offres_compte on prive.cat_offres (compte) where utilise_le is null and annule_le is null;
revoke all on prive.cat_offres from public, anon, authenticated;

-- appliquée par vg_catalogue_devis : un catalogue « à payer » prend la plus ancienne offre de sa boutique
create or replace function prive.offre_appliquer(p_id text) returns boolean
language plpgsql security definer set search_path = public as $$
declare c public.catalogues; o prive.cat_offres; m int;
begin
  select * into c from public.catalogues where id = p_id for update;
  if not found or c.statut <> 'a_payer' or c.prix <= 0 or c.bloque then return false; end if;
  select * into o from prive.cat_offres where compte = c.compte and utilise_le is null and annule_le is null
    order by le, id limit 1 for update skip locked;
  if not found then return false; end if;
  m := least(o.montant, c.prix);
  update prive.cat_offres set utilise_le = now(), utilise_serie = c.serie where id = o.id;
  if m >= c.prix then
    update public.catalogues set montant_paye = montant_paye + m, offert = offert + m, prix = 0, pages_ok = pages,
      statut = 'paye', paye_le = now(), paye_par = o.par, motif = 'Offert par VIGIE', maj_le = now() where id = c.id;
  else
    update public.catalogues set montant_paye = montant_paye + m, offert = offert + m, prix = prix - m,
      motif = 'VIGIE vous offre ' || m || ' F sur ce catalogue', maj_le = now() where id = c.id;
  end if;
  return true;
end $$;
revoke all on function prive.offre_appliquer(text) from public, anon, authenticated;

create or replace function public.vg_catalogue_devis(p_compte uuid, p_id text, p_pages integer, p_titre text, p_disposition integer)
 returns json language plpgsql security definer set search_path to 'public' as $function$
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
  r := public.vg_catalogue_devis(p_compte, p_id, p_pages, p_titre);
  if r->>'err' is not null then return r; end if;
  if neuf or d is null then
    update public.catalogues set disposition = p_disposition where id = p_id and compte = p_compte;
  end if;
  -- 1.39b : montant offert par VIGIE
  if prive.offre_appliquer(p_id) then
    select prive.etat(c) into r from public.catalogues c where c.id = p_id;
  end if;
  return (r::jsonb || jsonb_build_object('disposition', p_disposition))::json;
end $function$;

-- ---------- Back office ----------
-- supprimer (option : rendre le gratuit, offrir le montant déjà payé)
create or replace function public.admin_catalogue_supprimer(p_serie text, p_motif text default null,
  p_rendre_gratuit boolean default false, p_offrir boolean default false)
returns json language plpgsql security definer set search_path = public as $$
declare c public.catalogues; m int := 0;
begin
  perform public.admin_exiger(3);
  select * into c from public.catalogues where serie = upper(trim(p_serie)) for update;
  if not found then raise exception 'catalogue'; end if;
  if c.supprime_le is not null then raise exception 'deja_supprime'; end if;
  if c.statut = 'declare' then raise exception 'paiement_en_attente'; end if;
  p_motif := nullif(left(regexp_replace(trim(coalesce(p_motif, '')), '[\r\n<>]', ' ', 'g'), 120), '');
  update public.catalogues set supprime_le = now(), bloque = true, motif = coalesce(p_motif, 'Supprimé par VIGIE'),
    gratuit = case when p_rendre_gratuit then false else gratuit end, maj_le = now() where id = c.id;
  if p_offrir then
    m := greatest(c.montant_paye - c.offert, 0);
    if m >= 500 then
      insert into prive.cat_offres(compte, montant, motif, par) values (c.compte, m, 'Remplace ' || c.serie, auth.uid());
    else m := 0; end if;
  end if;
  perform public.admin_noter('catalogue_supprime', c.serie || ' · ' || coalesce(c.boutique, c.tel)
    || case when p_rendre_gratuit and c.gratuit then ' · gratuit rendu' else '' end
    || case when m > 0 then ' · ' || m || ' F offerts' else '' end);
  return json_build_object('serie', c.serie, 'gratuit_rendu', p_rendre_gratuit and c.gratuit, 'offert', m);
end $$;

-- modifier : prolonger, mettre en pause ou remettre en ligne
create or replace function public.admin_catalogue_modifier(p_serie text, p_jours int default 0, p_bloque boolean default null)
returns json language plpgsql security definer set search_path = public as $$
declare c public.catalogues;
begin
  perform public.admin_exiger(3);
  if coalesce(p_jours, 0) not between 0 and 90 then raise exception 'jours'; end if;
  select * into c from public.catalogues where serie = upper(trim(p_serie)) for update;
  if not found then raise exception 'catalogue'; end if;
  if c.supprime_le is not null or c.pages_effacees_le is not null then raise exception 'supprime'; end if;
  update public.catalogues set prolonge_jours = prolonge_jours + coalesce(p_jours, 0),
    bloque = coalesce(p_bloque, bloque), maj_le = now() where id = c.id returning * into c;
  perform public.admin_noter('catalogue_modifie', c.serie || ' · ' || coalesce(c.boutique, c.tel)
    || case when coalesce(p_jours, 0) > 0 then ' · +' || p_jours || ' j' else '' end
    || case when p_bloque is true then ' · en pause' when p_bloque is false then ' · remis en ligne' else '' end);
  return json_build_object('serie', c.serie, 'fin', prive.cat_fin(c), 'validite', prive.cat_etat(c), 'bloque', c.bloque);
end $$;

-- ajouter : offrir un montant sur le prochain catalogue payant
create or replace function public.admin_offrir(p_compte uuid, p_montant int, p_motif text default null)
returns json language plpgsql security definer set search_path = public as $$
declare i bigint; b text;
begin
  perform public.admin_exiger(3);
  if p_montant is null or p_montant not between 500 and 100000 then raise exception 'montant'; end if;
  if not exists (select 1 from prive.acces where compte = p_compte) then raise exception 'compte'; end if;
  insert into prive.cat_offres(compte, montant, motif, par)
    values (p_compte, p_montant, nullif(left(regexp_replace(trim(coalesce(p_motif, '')), '[\r\n<>]', ' ', 'g'), 120), ''), auth.uid())
    returning id into i;
  select boutique into b from public.comptes where id = p_compte;
  perform public.admin_noter('catalogue_offert', p_montant || ' F · ' || coalesce(b, p_compte::text));
  return json_build_object('id', i, 'montant', p_montant);
end $$;

create or replace function public.admin_offres(p_compte uuid)
returns table(id bigint, montant int, motif text, le timestamptz, par text, utilise_serie text, utilise_le timestamptz, annule_le timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_exiger(1);
  return query select o.id, o.montant, o.motif, o.le, coalesce(m.nom, u.email::text), o.utilise_serie, o.utilise_le, o.annule_le
    from prive.cat_offres o left join public.admins m on m.id = o.par left join auth.users u on u.id = o.par
    where o.compte = p_compte order by o.le desc limit 50;
end $$;

create or replace function public.admin_offre_annuler(p_id bigint)
returns boolean language plpgsql security definer set search_path = public as $$
declare o prive.cat_offres;
begin
  perform public.admin_exiger(3);
  update prive.cat_offres set annule_le = now() where id = p_id and utilise_le is null and annule_le is null returning * into o;
  if not found then return false; end if;
  perform public.admin_noter('offre_annulee', o.montant || ' F');
  return true;
end $$;

-- liste des catalogues : + gratuit, en pause, offert, jours ajoutés
drop function if exists public.admin_catalogues(text, text);
create or replace function public.admin_catalogues(p_statut text default null, p_q text default '')
returns table(serie text, id text, titre text, boutique text, tel text, client text, pages int, pages_ok int, prix int,
              montant_paye int, statut text, wave_ref text, motif text, cree_le timestamptz, declare_le timestamptz,
              paye_le timestamptz, paye_par text, disposition smallint, activite text,
              validite text, fin timestamptz, suppr timestamptz,
              gratuit boolean, bloque boolean, offert int, prolonge_jours int, supprime_le timestamptz)
language plpgsql stable security definer set search_path = public as $$
declare q text := lower(trim(coalesce(p_q, '')));
begin
  perform public.admin_exiger(1);
  return query select c.serie, c.id, c.titre, c.boutique, c.tel, a.serie, c.pages, c.pages_ok, c.prix, c.montant_paye,
      c.statut, c.wave_ref, c.motif, c.cree_le, c.declare_le, c.paye_le, coalesce(m.nom, u.email::text), c.disposition, co.activite,
      prive.cat_etat(c), prive.cat_fin(c), prive.cat_suppr(c),
      c.gratuit, c.bloque, c.offert, c.prolonge_jours, c.supprime_le
    from public.catalogues c left join prive.acces a on a.compte = c.compte left join public.comptes co on co.id = c.compte
      left join public.admins m on m.id = c.paye_par left join auth.users u on u.id = c.paye_par
    where (p_statut is null or c.statut = p_statut)
      and (q = '' or lower(coalesce(c.boutique, '')) like '%' || q || '%' or c.tel like '%' || q || '%'
           or lower(c.serie) like '%' || q || '%' or lower(coalesce(a.serie, '')) like '%' || q || '%'
           or lower(coalesce(c.wave_ref, '')) like '%' || q || '%')
    order by (c.statut = 'declare') desc, c.declare_le desc nulls last, c.cree_le desc limit 300;
end $$;

-- « Encaissé » : sans les montants offerts
create or replace function public.admin_catalogues_chiffres()
returns json language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_exiger(2);
  return (select json_build_object('total', count(*), 'payants', count(*) filter (where montant_paye - offert > 0),
    'attente', count(*) filter (where statut = 'declare'), 'a_payer', count(*) filter (where statut = 'a_payer'),
    'encaisse', coalesce(sum(montant_paye - offert), 0),
    'encaisse_mois', coalesce(sum(montant_paye - offert) filter (where paye_le >= date_trunc('month', now())), 0),
    'offert', coalesce(sum(offert), 0))
    from public.catalogues);
end $$;

create or replace function public.admin_vendeurs(p_q text default '')
returns table(client text, boutique text, tel text, verifie boolean, catalogues bigint, payes bigint, en_attente bigint, encaisse bigint, dernier timestamptz)
language plpgsql stable security definer set search_path = public as $$
declare q text := lower(trim(coalesce(p_q, '')));
begin
  perform public.admin_exiger(1);
  return query select a.serie, co.boutique, a.tel, a.tel_verifie, count(c.id), count(c.id) filter (where c.montant_paye - c.offert > 0),
      count(c.id) filter (where c.statut = 'declare'), coalesce(sum(c.montant_paye - c.offert), 0)::bigint, max(c.cree_le)
    from prive.acces a left join public.comptes co on co.id = a.compte left join public.catalogues c on c.compte = a.compte
    where q = '' or lower(coalesce(co.boutique, '')) like '%' || q || '%' or a.tel like '%' || q || '%' or lower(coalesce(a.serie, '')) like '%' || q || '%'
    group by a.serie, co.boutique, a.tel, a.tel_verifie
    order by count(c.id) desc, a.serie limit 300;
end $$;

revoke all on function public.admin_catalogue_supprimer(text, text, boolean, boolean), public.admin_catalogue_modifier(text, int, boolean),
  public.admin_offrir(uuid, int, text), public.admin_offres(uuid), public.admin_offre_annuler(bigint),
  public.admin_catalogues(text, text), public.admin_catalogues_chiffres(), public.admin_vendeurs(text) from public, anon;
grant execute on function public.admin_catalogue_supprimer(text, text, boolean, boolean), public.admin_catalogue_modifier(text, int, boolean),
  public.admin_offrir(uuid, int, text), public.admin_offres(uuid), public.admin_offre_annuler(bigint),
  public.admin_catalogues(text, text), public.admin_catalogues_chiffres(), public.admin_vendeurs(text) to authenticated;
revoke all on function public.vg_catalogue_devis(uuid, text, int, text, int) from public, anon, authenticated;
grant execute on function public.vg_catalogue_devis(uuid, text, int, text, int) to service_role;
