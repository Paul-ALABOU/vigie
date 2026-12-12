-- =====================================================================
-- VIGIE 1.26 — partie D : numéros de série, catalogues payants (Wave), confirmation au back office
-- À exécuter après les parties A et C, dans SQL Editor (ou par migration).
--
--  * Chaque boutique (client de VIGIE) reçoit un numéro de série VG-00001… : visible au back office seulement.
--  * Chaque catalogue reçoit un numéro de série VC-000001… : la boutique voit ceux de ses catalogues,
--    le lecteur du catalogue (livre/) l'affiche en pied de page, le back office les voit tous.
--  * Prix selon le nombre de pages d'articles (couverture, sommaire et dernière page non comptées) :
--    réglable par le chef d'agence. Par défaut : 1 à 3 pages gratuit, 4 à 6 : 2 000 F, 7 : 3 000 F,
--    8 à 20 : 5 000 F, 20 pages au plus.
--  * Paiement Wave sur le numéro de VIGIE (réglé au back office par le chef d'agence). Le commerçant paie
--    avec la référence du catalogue puis touche « J'ai payé » ; le chef d'agence confirme la réception
--    du montant exact. Le serveur ne signe la mise en ligne que pour les pages débloquées.
-- Tout est vérifié ici : masquer un bouton dans l'appli ne suffit jamais.
-- =====================================================================

-- ---------- 1. Numéro de série des boutiques (back office seulement) ----------
create sequence if not exists prive.serie_client;
alter table prive.acces add column if not exists serie text;
with s as (
  select a.compte, row_number() over (order by u.created_at, a.compte) n
  from prive.acces a join auth.users u on u.id = a.compte where a.serie is null)
update prive.acces a
   set serie = 'VG-' || lpad(((select coalesce(max(substr(serie, 4)::int), 0) from prive.acces where serie is not null) + s.n)::text, 5, '0')
  from s where s.compte = a.compte;
select case when (select count(*) from prive.acces where serie is not null) > 0
  then setval('prive.serie_client', (select max(substr(serie, 4)::int) from prive.acces), true)
  else setval('prive.serie_client', 1, false) end;
alter table prive.acces alter column serie set default 'VG-' || lpad(nextval('prive.serie_client')::text, 5, '0');
create unique index if not exists acces_serie on prive.acces (serie);

-- ---------- 2. Catalogues : numéro de série, pages, prix, paiement ----------
create sequence if not exists prive.serie_catalogue;
alter table public.catalogues add column if not exists serie text;
alter table public.catalogues add column if not exists titre text;
alter table public.catalogues add column if not exists pages int not null default 0;        -- pages d'articles demandées
alter table public.catalogues add column if not exists pages_ok int not null default 0;     -- pages d'articles débloquées
alter table public.catalogues add column if not exists prix int not null default 0;         -- montant encore dû
alter table public.catalogues add column if not exists montant_paye int not null default 0; -- total déjà reçu
alter table public.catalogues add column if not exists statut text not null default 'gratuit';
alter table public.catalogues add column if not exists wave_ref text;
alter table public.catalogues add column if not exists motif text;
alter table public.catalogues add column if not exists declare_le timestamptz;
alter table public.catalogues add column if not exists paye_le timestamptz;
alter table public.catalogues add column if not exists paye_par uuid;
alter table public.catalogues add column if not exists maj_le timestamptz not null default now();
alter table public.catalogues drop constraint if exists catalogues_statut_ok;
alter table public.catalogues add constraint catalogues_statut_ok check (statut in ('gratuit', 'a_payer', 'declare', 'paye', 'refuse'));
-- Catalogues enregistrés avant la 1.26 : déjà en ligne, ils restent lisibles en entier.
with s as (select id, row_number() over (order by cree_le, id) n from public.catalogues where serie is null)
update public.catalogues c
   set serie = 'VC-' || lpad(((select coalesce(max(substr(serie, 4)::int), 0) from public.catalogues where serie is not null) + s.n)::text, 6, '0'),
       pages_ok = greatest(c.pages_ok, 60)
  from s where s.id = c.id;
select case when (select count(*) from public.catalogues where serie is not null) > 0
  then setval('prive.serie_catalogue', (select max(substr(serie, 4)::int) from public.catalogues), true)
  else setval('prive.serie_catalogue', 1, false) end;
alter table public.catalogues alter column serie set default 'VC-' || lpad(nextval('prive.serie_catalogue')::text, 6, '0');
alter table public.catalogues alter column serie set not null;
create unique index if not exists catalogues_serie on public.catalogues (serie);
create index if not exists catalogues_compte on public.catalogues (compte, cree_le desc);
create index if not exists catalogues_statut on public.catalogues (statut) where statut in ('a_payer', 'declare');
-- La boutique lit seulement ses catalogues (politique de la partie A) ; personne n'écrit directement.
revoke insert, update, delete on public.catalogues from anon, authenticated;

-- ---------- 3. Réglages : tarifs et numéro Wave ----------
insert into prive.reglages values ('tarifs', '[[3,0],[6,2000],[7,3000],[20,5000]]') on conflict do nothing;
insert into prive.reglages values ('catalogues_par_jour', '30') on conflict do nothing;

-- Prix d'un catalogue de p_pages pages d'articles (null : trop de pages).
create or replace function prive.prix(p_pages int) returns int
language sql stable set search_path = public as $$
  select (t->>1)::int from jsonb_array_elements((select valeur::jsonb from prive.reglages where cle = 'tarifs')) t
   where p_pages >= 1 and p_pages <= (t->>0)::int order by (t->>0)::int limit 1
$$;

-- État d'un catalogue tel que la boutique le voit (jamais le numéro de série de la boutique).
create or replace function prive.etat(c public.catalogues) returns json
language sql stable set search_path = public as $$
  select json_build_object('id', c.id, 'serie', c.serie, 'titre', c.titre, 'pages', c.pages, 'pages_ok', c.pages_ok,
    'prix', c.prix, 'statut', c.statut, 'motif', c.motif, 'wave_ref', c.wave_ref,
    'wave', case when c.statut in ('a_payer', 'declare', 'refuse') then (select valeur from prive.reglages where cle = 'wave_numero') end,
    'tarifs', (select valeur::json from prive.reglages where cle = 'tarifs'))
$$;

-- ---------- 4. Fonctions appelées par la fonction serveur « catalogue » (service_role seulement) ----------
-- Devis : réserve l'identifiant pour la boutique, donne le numéro de série et le prix des pages demandées.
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
    -- paiement annoncé, en attente de confirmation : rien ne change (le montant attendu reste le même)
    update public.catalogues set titre = coalesce(p_titre, titre), maj_le = now() where id = p_id returning * into c;
  elsif p_pages <= c.pages_ok then
    -- déjà débloqué pour ce nombre de pages : rien à payer (une demande plus grande non payée est annulée)
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, prix = 0, wave_ref = null, motif = null,
      statut = case when montant_paye > 0 then 'paye' else 'gratuit' end, maj_le = now() where id = p_id returning * into c;
  elsif c.statut = 'declare' then
    return json_build_object('err', 'en_attente', 'etat', prive.etat(c));
  else
    du := pr - c.montant_paye;
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, prix = greatest(du, 0),
      statut = case when du <= 0 then (case when c.montant_paye > 0 then 'paye' else 'gratuit' end) else 'a_payer' end,
      pages_ok = case when du <= 0 then p_pages else pages_ok end, wave_ref = null, motif = null, maj_le = now()
     where id = p_id returning * into c;
  end if;
  return prive.etat(c);
end $$;

-- « J'ai payé » : la boutique donne la référence de la transaction Wave (facultative).
create or replace function public.vg_catalogue_declarer(p_compte uuid, p_id text, p_ref text)
returns json language plpgsql security definer set search_path = public as $$
declare c public.catalogues;
begin
  select * into c from public.catalogues where id = p_id and compte = p_compte for update;
  if not found then return json_build_object('err', 'identifiant'); end if;
  if c.statut not in ('a_payer', 'refuse') then return prive.etat(c); end if;
  if (select count(*) from public.catalogues where compte = p_compte and statut = 'declare') >= 10 then
    return json_build_object('err', 'limite');
  end if;
  update public.catalogues set statut = 'declare', declare_le = now(), motif = null, maj_le = now(),
    wave_ref = nullif(left(regexp_replace(upper(coalesce(p_ref, '')), '[^A-Z0-9.-]', '', 'g'), 30), '')
   where id = p_id returning * into c;
  return prive.etat(c);
end $$;

create or replace function public.vg_catalogue_etat(p_compte uuid, p_id text)
returns json language plpgsql stable security definer set search_path = public as $$
declare c public.catalogues;
begin
  select * into c from public.catalogues where id = p_id and compte = p_compte;
  if not found then return json_build_object('err', 'identifiant'); end if;
  return prive.etat(c);
end $$;

-- Mise en ligne : p_total images = pages d'articles débloquées + couverture, sommaire, « Coups de cœur » et dernière page.
create or replace function public.vg_catalogue_signable(p_compte uuid, p_id text, p_total int)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.catalogues where id = p_id and compte = p_compte and not bloque
                  and p_total between 1 and pages_ok + 4)
$$;

do $$ declare f text; begin
  foreach f in array array['vg_catalogue_devis(uuid,text,int,text)', 'vg_catalogue_declarer(uuid,text,text)',
    'vg_catalogue_etat(uuid,text)', 'vg_catalogue_signable(uuid,text,int)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
    execute format('grant execute on function public.%s to service_role', f);
  end loop;
end $$;
revoke all on function prive.prix(int) from public, anon, authenticated;
revoke all on function prive.etat(public.catalogues) from public, anon, authenticated;

-- ---------- 5. Lecture publique d'un catalogue : + numéro de série et pages débloquées ----------
drop function if exists public.catalogue_info(text);
create or replace function public.catalogue_info(p_id text)
returns table(tel text, boutique text, bloque boolean, verifie boolean, serie text, pages_max int)
language sql stable security definer set search_path = public as $$
  select c.tel, c.boutique, c.bloque, coalesce(a.tel_verifie and a.tel = c.tel, false), c.serie, c.pages_ok + 4
  from public.catalogues c left join prive.acces a on a.compte = c.compte
  where c.id = p_id and p_id ~ '^[a-z0-9]{12}$'
$$;
revoke all on function public.catalogue_info(text) from public;
grant execute on function public.catalogue_info(text) to anon, authenticated;

-- ---------- 6. Back office ----------
-- Catalogues (tous niveaux) : avec le numéro de série de la boutique.
create or replace function public.admin_catalogues(p_statut text default null, p_q text default '')
returns table(serie text, id text, titre text, boutique text, tel text, client text, pages int, pages_ok int, prix int,
              montant_paye int, statut text, wave_ref text, motif text, cree_le timestamptz, declare_le timestamptz,
              paye_le timestamptz, paye_par text)
language plpgsql stable security definer set search_path = public as $$
declare q text := lower(trim(coalesce(p_q, '')));
begin
  perform public.admin_exiger(1);
  return query select c.serie, c.id, c.titre, c.boutique, c.tel, a.serie, c.pages, c.pages_ok, c.prix, c.montant_paye,
      c.statut, c.wave_ref, c.motif, c.cree_le, c.declare_le, c.paye_le, coalesce(m.nom, u.email::text)
    from public.catalogues c left join prive.acces a on a.compte = c.compte
      left join public.admins m on m.id = c.paye_par left join auth.users u on u.id = c.paye_par
    where (p_statut is null or c.statut = p_statut)
      and (q = '' or lower(coalesce(c.boutique, '')) like '%' || q || '%' or c.tel like '%' || q || '%'
           or lower(c.serie) like '%' || q || '%' or lower(coalesce(a.serie, '')) like '%' || q || '%'
           or lower(coalesce(c.wave_ref, '')) like '%' || q || '%')
    order by (c.statut = 'declare') desc, c.declare_le desc nulls last, c.cree_le desc limit 300;
end $$;

-- Vendeurs (boutiques) : numéro de série et nombre de catalogues produits.
create or replace function public.admin_vendeurs(p_q text default '')
returns table(client text, boutique text, tel text, verifie boolean, catalogues bigint, payes bigint,
              en_attente bigint, encaisse bigint, dernier timestamptz)
language plpgsql stable security definer set search_path = public as $$
declare q text := lower(trim(coalesce(p_q, '')));
begin
  perform public.admin_exiger(1);
  return query select a.serie, co.boutique, a.tel, a.tel_verifie, count(c.id), count(c.id) filter (where c.montant_paye > 0),
      count(c.id) filter (where c.statut = 'declare'), coalesce(sum(c.montant_paye), 0)::bigint, max(c.cree_le)
    from prive.acces a left join public.comptes co on co.id = a.compte left join public.catalogues c on c.compte = a.compte
    where q = '' or lower(coalesce(co.boutique, '')) like '%' || q || '%' or a.tel like '%' || q || '%' or lower(coalesce(a.serie, '')) like '%' || q || '%'
    group by a.serie, co.boutique, a.tel, a.tel_verifie
    order by count(c.id) desc, a.serie limit 300;
end $$;

-- Chiffres (manager et chef d'agence).
create or replace function public.admin_catalogues_chiffres()
returns json language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_exiger(2);
  return (select json_build_object('total', count(*), 'payants', count(*) filter (where montant_paye > 0),
    'attente', count(*) filter (where statut = 'declare'), 'a_payer', count(*) filter (where statut = 'a_payer'),
    'encaisse', coalesce(sum(montant_paye), 0),
    'encaisse_mois', coalesce(sum(montant_paye) filter (where paye_le >= date_trunc('month', now())), 0))
    from public.catalogues);
end $$;

-- Confirmer un paiement Wave : chef d'agence seulement, montant exact reçu.
create or replace function public.admin_paiement_confirmer(p_serie text, p_montant int)
returns json language plpgsql security definer set search_path = public as $$
declare c public.catalogues;
begin
  perform public.admin_exiger(3);
  select * into c from public.catalogues where serie = upper(trim(p_serie)) for update;
  if not found then raise exception 'catalogue'; end if;
  if c.statut not in ('declare', 'a_payer') or c.prix <= 0 then raise exception 'statut'; end if;
  if p_montant is distinct from c.prix then raise exception 'montant'; end if;
  update public.catalogues set montant_paye = montant_paye + prix, prix = 0, pages_ok = pages, statut = 'paye',
    paye_le = now(), paye_par = auth.uid(), motif = null, maj_le = now() where id = c.id returning * into c;
  perform public.admin_noter('paiement_confirme', c.serie || ' · ' || p_montant || ' F · ' || coalesce(c.boutique, c.tel));
  return prive.etat(c);
end $$;

-- Refuser une déclaration (rien reçu, mauvais montant) : chef d'agence seulement, avec un motif.
create or replace function public.admin_paiement_refuser(p_serie text, p_motif text)
returns json language plpgsql security definer set search_path = public as $$
declare c public.catalogues;
begin
  perform public.admin_exiger(3);
  p_motif := left(regexp_replace(trim(coalesce(p_motif, '')), '[\r\n<>]', ' ', 'g'), 120);
  if p_motif = '' then raise exception 'motif'; end if;
  select * into c from public.catalogues where serie = upper(trim(p_serie)) for update;
  if not found then raise exception 'catalogue'; end if;
  if c.statut <> 'declare' then raise exception 'statut'; end if;
  update public.catalogues set statut = 'refuse', motif = p_motif, maj_le = now() where id = c.id returning * into c;
  perform public.admin_noter('paiement_refuse', c.serie || ' · ' || p_motif);
  return prive.etat(c);
end $$;

-- Numéro Wave qui reçoit les paiements : lecture tous niveaux, changement chef d'agence seulement.
create or replace function public.admin_wave(p_tel text)
returns text language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_exiger(case when p_tel is null then 1 else 3 end);
  if p_tel is not null then
    p_tel := regexp_replace(p_tel, '\D', '', 'g');
    if p_tel !~ '^\d{8,15}$' then raise exception 'numero'; end if;
    insert into prive.reglages values ('wave_numero', p_tel) on conflict (cle) do update set valeur = excluded.valeur;
    perform public.admin_noter('numero_wave', p_tel);
  end if;
  return (select valeur from prive.reglages where cle = 'wave_numero');
end $$;

-- Tarifs : [[pages max, prix], …] par ordre croissant. Lecture tous niveaux, changement chef d'agence seulement.
create or replace function public.admin_tarifs(p_tarifs jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare e jsonb; prev int := 0; n int := 0;
begin
  perform public.admin_exiger(case when p_tarifs is null then 1 else 3 end);
  if p_tarifs is not null then
    if jsonb_typeof(p_tarifs) <> 'array' or jsonb_array_length(p_tarifs) not between 1 and 8 then raise exception 'tarifs'; end if;
    for e in select * from jsonb_array_elements(p_tarifs) loop
      n := n + 1;
      if jsonb_typeof(e) <> 'array' or jsonb_array_length(e) <> 2 or jsonb_typeof(e->0) <> 'number' or jsonb_typeof(e->1) <> 'number'
         or (e->>0)::numeric <> floor((e->>0)::numeric) or (e->>1)::numeric <> floor((e->>1)::numeric)
         or (e->>0)::int <= prev or (e->>0)::int > 40 or (e->>1)::int not between 0 and 1000000 then
        raise exception 'tarifs';
      end if;
      prev := (e->>0)::int;
    end loop;
    insert into prive.reglages values ('tarifs', p_tarifs::text) on conflict (cle) do update set valeur = excluded.valeur;
    perform public.admin_noter('tarifs', p_tarifs::text);
  end if;
  return (select valeur::jsonb from prive.reglages where cle = 'tarifs');
end $$;

do $$ declare f text; begin
  foreach f in array array['admin_catalogues(text,text)', 'admin_vendeurs(text)', 'admin_catalogues_chiffres()',
    'admin_paiement_confirmer(text,int)', 'admin_paiement_refuser(text,text)', 'admin_wave(text)', 'admin_tarifs(jsonb)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
