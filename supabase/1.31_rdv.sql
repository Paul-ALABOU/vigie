-- =====================================================================
-- VIGIE 1.31 — rendez-vous pour les salons (coiffure et couture), état du compte pour l'appli.
-- À exécuter après 1.30_statuts.sql.
--
--  * Types de boutique en mode « rendez-vous » : coiffure homme, coiffure dame, couture homme,
--    couture dame, couture mixte (choix de Paul, 12 déc.), et prestations de services (rendez-vous par
--    défaut, modifiable plus tard dans prive.rdv_type). Le type vient de public.comptes.activite.
--  * Le client final choisit ses modèles dans le catalogue, puis un jour et une heure parmi les
--    horaires d'ouverture réglés par le vendeur (pas de 30 minutes). Un seul client par créneau.
--  * La durée du rendez-vous est fixée par le vendeur quand il confirme (10 minutes à 8 heures).
--  * Le serveur décide de tout (créneau libre, horaires, limites) : jamais le fichier du catalogue.
--  * Faux numéros (gratuit, sans SMS) : une demande reçoit un code unique (ex. K7Q2MD) que le client
--    envoie lui-même au salon par WhatsApp. Le salon voit ainsi le vrai numéro et ne confirme qu'après
--    avoir reçu ce code. Une demande NE BLOQUE AUCUN CRÉNEAU : seul un rendez-vous confirmé par le
--    salon occupe l'heure (un seul client par créneau). Une demande non confirmée expire après 48 h
--    ou à l'heure demandée. On ne peut donc plus remplir l'agenda d'un salon avec de faux numéros.
--  * Limites en plus : 2 demandes en attente par numéro et par boutique, 5 demandes par numéro et
--    par jour, 30 demandes par boutique et par jour.
-- =====================================================================

-- ---------- 1. Horaires d'ouverture (réglés par le vendeur dans l'appli) ----------
-- jours : {"1":["08:00","18:00"], …}  clé = jour ISO (1 = lundi … 7 = dimanche) ; jour absent = fermé.
create table if not exists prive.horaires (
  compte uuid primary key references auth.users(id) on delete cascade,
  jours jsonb not null default '{}'::jsonb,
  maj_le timestamptz not null default now()
);
alter table prive.horaires enable row level security;

-- ---------- 2. Rendez-vous ----------
create sequence if not exists prive.rdv_seq;
create table if not exists prive.rdv (
  id bigint primary key default nextval('prive.rdv_seq'),
  ref text not null unique,
  compte uuid not null references auth.users(id) on delete cascade,
  catalogue text,
  client_nom text not null,
  client_tel text not null,
  modeles jsonb not null default '[]'::jsonb,
  jour date not null,
  heure time not null,
  duree int check (duree is null or duree between 10 and 480),
  statut text not null default 'demande' check (statut in ('demande', 'confirme', 'refuse', 'annule')),
  cree_le timestamptz not null default now(),
  traite_le timestamptz,
  code text not null default upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6))
);
alter table prive.rdv enable row level security;
-- un seul client confirmé par heure de début (le chevauchement des durées est vérifié à la confirmation)
create unique index if not exists rdv_creneau_un on prive.rdv (compte, jour, heure) where statut = 'confirme';
create index if not exists rdv_compte_idx on prive.rdv (compte, statut, jour);
create index if not exists rdv_tel_idx on prive.rdv (client_tel, cree_le);

-- ---------- 3. Outils ----------
create or replace function prive.rdv_type(a text) returns boolean language sql immutable as $$
  select coalesce(a in ('coiffure_h', 'coiffure_f', 'couture_h', 'couture_f', 'couture_mixte', 'services'), false)
$$;
create or replace function prive.rdv_maintenant() returns timestamp language sql stable as $$
  select (now() at time zone 'Africa/Abidjan')
$$;
-- demande encore valable : pas confirmée, moins de 48 h, heure demandée pas encore passée
create or replace function prive.rdv_vivant(r prive.rdv) returns boolean language sql stable as $$
  select r.statut = 'demande' and r.cree_le > now() - interval '48 hours' and (r.jour + r.heure) > prive.rdv_maintenant()
$$;
-- boutique d'un catalogue qui prend des rendez-vous : catalogue valable, boutique active et de type salon
create or replace function prive.rdv_boutique(p_id text) returns uuid
language sql stable security definer set search_path = public as $$
  select c.compte from public.catalogues c join public.comptes co on co.id = c.compte
  where c.id = p_id and p_id ~ '^[a-z0-9]{12}$' and not c.bloque and prive.cat_etat(c) = 'valable'
    and prive.statut_de(c.compte) <> 'inactif' and prive.rdv_type(co.activite)
$$;
-- le créneau [h, h + d) est-il libre ? Seuls les rendez-vous CONFIRMÉS occupent l'heure (une demande ne bloque rien)
create or replace function prive.rdv_libre(p_compte uuid, p_jour date, p_heure time, p_duree int, p_sauf bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (
    select 1 from prive.rdv r
    where r.compte = p_compte and r.jour = p_jour and r.id is distinct from p_sauf and r.statut = 'confirme'
      and r.heure < p_heure + make_interval(mins => p_duree)
      and p_heure < r.heure + make_interval(mins => coalesce(r.duree, 30)))
$$;
-- horaires d'un jour donné : [de, a] ou null si fermé
create or replace function prive.rdv_plage(p_compte uuid, p_jour date, out de time, out a time)
language sql stable security definer set search_path = public as $$
  select (h.jours -> extract(isodow from p_jour)::int::text ->> 0)::time, (h.jours -> extract(isodow from p_jour)::int::text ->> 1)::time
  from prive.horaires h where h.compte = p_compte
$$;

-- ---------- 4. Le catalogue dit s'il prend des rendez-vous (décision du serveur) ----------
drop function if exists public.catalogue_info(text);
create or replace function public.catalogue_info(p_id text)
returns table(tel text, boutique text, bloque boolean, verifie boolean, serie text, pages_max integer, validite text,
              fin timestamptz, suppr timestamptz, boutique_ok boolean, rdv boolean)
language sql stable security definer set search_path = public as $$
  select c.tel, c.boutique, c.bloque or prive.statut_de(c.compte) = 'inactif', coalesce(a.tel_verifie and a.tel = c.tel, false),
         c.serie, c.pages_ok + 4, prive.cat_etat(c), prive.cat_fin(c), prive.cat_suppr(c),
         prive.cat_boutique(c) and prive.statut_de(c.compte) <> 'inactif',
         prive.rdv_boutique(c.id) is not null
  from public.catalogues c left join prive.acces a on a.compte = c.compte
  where c.id = p_id and p_id ~ '^[a-z0-9]{12}$'
$$;
revoke all on function public.catalogue_info(text) from public;
grant execute on function public.catalogue_info(text) to anon, authenticated;

-- ---------- 5. Créneaux libres d'un jour (visionneuse, sans compte) ----------
-- Renvoie les horaires de la semaine et, pour le jour demandé, les heures de début encore libres.
create or replace function public.rdv_creneaux(p_id text, p_jour date default null)
returns json language plpgsql stable security definer set search_path = public as $$
declare v_c uuid := prive.rdv_boutique(p_id); v_j jsonb; v_p record; v_t time; v_lib text[] := '{}';
        v_now timestamp := prive.rdv_maintenant();
begin
  if v_c is null then return json_build_object('err', 'indisponible'); end if;
  select jours into v_j from prive.horaires where compte = v_c;
  if p_jour is not null and p_jour between v_now::date and v_now::date + 60 then
    select * into v_p from prive.rdv_plage(v_c, p_jour);
    if v_p.de is not null then
      v_t := v_p.de;
      while v_t + interval '30 minutes' <= v_p.a and v_t >= v_p.de loop
        if (p_jour + v_t) > v_now + interval '30 minutes' and prive.rdv_libre(v_c, p_jour, v_t, 30, null) then
          v_lib := v_lib || to_char(v_t, 'HH24:MI');
        end if;
        exit when v_t + interval '30 minutes' < v_t;  -- passage de minuit
        v_t := v_t + interval '30 minutes';
      end loop;
    end if;
  end if;
  return json_build_object('jours', coalesce(v_j, '{}'::jsonb), 'libres', to_json(v_lib), 'max', (v_now::date + 60));
end $$;
revoke all on function public.rdv_creneaux(text, date) from public;
grant execute on function public.rdv_creneaux(text, date) to anon, authenticated;

-- ---------- 6. Demande de rendez-vous (visionneuse, sans compte) ----------
create or replace function public.rdv_demander(p_id text, p_nom text, p_tel text, p_modeles jsonb, p_jour date, p_heure text)
returns json language plpgsql volatile security definer set search_path = public as $$
declare v_c uuid := prive.rdv_boutique(p_id); v_now timestamp := prive.rdv_maintenant(); v_p record;
        v_nom text := left(regexp_replace(trim(coalesce(p_nom, '')), '[\x00-\x1f<>]', '', 'g'), 60);
        v_tel text := regexp_replace(coalesce(p_tel, ''), '\D', '', 'g'); v_h time; v_m jsonb := '[]'::jsonb; e jsonb; v_id bigint; v_ref text; v_code text;
begin
  if v_c is null then return json_build_object('err', 'indisponible'); end if;
  if length(v_nom) < 2 then return json_build_object('err', 'nom'); end if;
  if length(v_tel) = 10 then v_tel := '225' || v_tel; end if;
  if v_tel !~ '^\d{8,15}$' then return json_build_object('err', 'tel'); end if;
  if coalesce(p_heure, '') !~ '^([01]\d|2[0-3]):[0-5]\d$' then return json_build_object('err', 'heure'); end if;
  v_h := p_heure::time;
  if p_jour is null or p_jour < v_now::date or p_jour > v_now::date + 60 or (p_jour + v_h) <= v_now + interval '30 minutes' then
    return json_build_object('err', 'date');
  end if;
  -- modèles choisis : 1 à 20, référence REF-… et nom court (texte seulement)
  if jsonb_typeof(p_modeles) <> 'array' or jsonb_array_length(p_modeles) = 0 then return json_build_object('err', 'modeles'); end if;
  for e in select * from jsonb_array_elements(p_modeles) limit 20 loop
    if jsonb_typeof(e) <> 'object' or coalesce(e ->> 'f', '') !~ '^REF-\d{3,5}$' then return json_build_object('err', 'modeles'); end if;
    v_m := v_m || jsonb_build_object('f', e ->> 'f', 'n', left(regexp_replace(coalesce(e ->> 'n', e ->> 'f'), '[\x00-\x1f<>]', '', 'g'), 60),
                                     'p', case when (e ->> 'p') ~ '^\d{1,9}$' then (e ->> 'p')::int end);
  end loop;
  -- dans les horaires, sur la grille de 30 minutes
  select * into v_p from prive.rdv_plage(v_c, p_jour);
  if v_p.de is null or v_h < v_p.de or v_h + interval '30 minutes' > v_p.a or v_h + interval '30 minutes' < v_h
     or mod((extract(epoch from (v_h - v_p.de)) / 60)::int, 30) <> 0 then
    return json_build_object('err', 'ferme');
  end if;
  -- limites contre les faux rendez-vous
  if (select count(*) from prive.rdv r where r.compte = v_c and r.client_tel = v_tel and prive.rdv_vivant(r)) >= 2 then
    return json_build_object('err', 'trop_attente');
  end if;
  if (select count(*) from prive.rdv where client_tel = v_tel and cree_le > now() - interval '1 day') >= 5
     or (select count(*) from prive.rdv where compte = v_c and cree_le > now() - interval '1 day') >= 30 then
    return json_build_object('err', 'trop');
  end if;
  perform pg_advisory_xact_lock(hashtextextended(v_c::text || p_jour::text, 0));
  if not prive.rdv_libre(v_c, p_jour, v_h, 30, null) then return json_build_object('err', 'pris'); end if;
  v_id := nextval('prive.rdv_seq'); v_ref := 'RDV-' || lpad(v_id::text, 6, '0');
  insert into prive.rdv (id, ref, compte, catalogue, client_nom, client_tel, modeles, jour, heure)
    values (v_id, v_ref, v_c, p_id, v_nom, v_tel, v_m, p_jour, v_h) returning code into v_code;
  return json_build_object('ref', v_ref, 'code', v_code, 'jour', p_jour, 'heure', to_char(v_h, 'HH24:MI'));
end $$;
revoke all on function public.rdv_demander(text, text, text, jsonb, date, text) from public;
grant execute on function public.rdv_demander(text, text, text, jsonb, date, text) to anon, authenticated;

-- ---------- 7. Côté vendeur (fonction serveur « compte », session vérifiée) ----------
create or replace function public.vg_horaires(p_compte uuid) returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('jours', coalesce((select jours from prive.horaires where compte = p_compte), '{}'::jsonb),
                           'rdv', coalesce((select prive.rdv_type(activite) from public.comptes where id = p_compte), false))
$$;
create or replace function public.vg_horaires_set(p_compte uuid, p_jours jsonb) returns json
language plpgsql volatile security definer set search_path = public as $$
declare k text; v jsonb; o jsonb := '{}'::jsonb;
begin
  if jsonb_typeof(p_jours) <> 'object' then return json_build_object('err', 'donnees'); end if;
  for k, v in select * from jsonb_each(p_jours) loop
    if k !~ '^[1-7]$' or jsonb_typeof(v) <> 'array' or jsonb_array_length(v) <> 2
       or coalesce(v ->> 0, '') !~ '^([01]\d|2[0-3]):[0-5]\d$' or coalesce(v ->> 1, '') !~ '^([01]\d|2[0-3]):[0-5]\d$|^24:00$'
       or (v ->> 0) >= (v ->> 1) then
      return json_build_object('err', 'donnees');
    end if;
    o := o || jsonb_build_object(k, jsonb_build_array(v ->> 0, case when v ->> 1 = '24:00' then '23:59' else v ->> 1 end));
  end loop;
  insert into prive.horaires (compte, jours, maj_le) values (p_compte, o, now())
    on conflict (compte) do update set jours = excluded.jours, maj_le = now();
  return json_build_object('ok', true, 'jours', o);
end $$;
create or replace function public.vg_rdv_liste(p_compte uuid) returns json
language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(x order by x.ordre, x.jour, x.heure), '[]'::json) from (
    select r.ref, r.client_nom as nom, r.client_tel as tel, r.modeles, r.jour, to_char(r.heure, 'HH24:MI') as heure, r.duree,
           case when r.statut = 'demande' and not prive.rdv_vivant(r) then 'expire' else r.statut end as statut,
           case when r.statut = 'demande' then r.code end as code,
           case when prive.rdv_vivant(r) then (select count(*) from prive.rdv o where o.compte = r.compte and o.jour = r.jour
                and o.heure = r.heure and o.id <> r.id and prive.rdv_vivant(o)) end as autres,
           r.cree_le, case when prive.rdv_vivant(r) then 0 when r.statut = 'confirme' and r.jour >= prive.rdv_maintenant()::date then 1 else 2 end as ordre
    from prive.rdv r where r.compte = p_compte
      and (prive.rdv_vivant(r) or r.jour >= prive.rdv_maintenant()::date - 30)
    order by r.cree_le desc limit 150) x
$$;
create or replace function public.vg_rdv_confirmer(p_compte uuid, p_ref text, p_jour date, p_heure text, p_duree int)
returns json language plpgsql volatile security definer set search_path = public as $$
declare r prive.rdv; v_h time;
begin
  select * into r from prive.rdv where ref = p_ref and compte = p_compte for update;
  if not found then return json_build_object('err', 'introuvable'); end if;
  if not (r.statut = 'confirme' or prive.rdv_vivant(r)) then return json_build_object('err', 'statut'); end if;
  if coalesce(p_heure, '') !~ '^([01]\d|2[0-3]):[0-5]\d$' or p_duree is null or p_duree not between 10 and 480 then
    return json_build_object('err', 'donnees');
  end if;
  v_h := p_heure::time;
  if p_jour is null or p_jour < prive.rdv_maintenant()::date or p_jour > prive.rdv_maintenant()::date + 90
     or v_h + make_interval(mins => p_duree) < v_h then
    return json_build_object('err', 'date');
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_compte::text || p_jour::text, 0));
  if not prive.rdv_libre(p_compte, p_jour, v_h, p_duree, r.id) then return json_build_object('err', 'occupe'); end if;
  update prive.rdv set jour = p_jour, heure = v_h, duree = p_duree, statut = 'confirme', traite_le = now() where id = r.id;
  return json_build_object('ok', true, 'ref', r.ref, 'nom', r.client_nom, 'tel', r.client_tel, 'jour', p_jour,
                           'heure', to_char(v_h, 'HH24:MI'), 'duree', p_duree, 'change', (p_jour <> r.jour or v_h <> r.heure));
exception when unique_violation then return json_build_object('err', 'occupe');
end $$;
create or replace function public.vg_rdv_refuser(p_compte uuid, p_ref text) returns json
language plpgsql volatile security definer set search_path = public as $$
declare r prive.rdv;
begin
  update prive.rdv set statut = case when statut = 'confirme' then 'annule' else 'refuse' end, traite_le = now()
    where ref = p_ref and compte = p_compte and statut in ('demande', 'confirme') returning * into r;
  if not found then return json_build_object('err', 'introuvable'); end if;
  return json_build_object('ok', true, 'ref', r.ref, 'nom', r.client_nom, 'tel', r.client_tel, 'jour', r.jour,
                           'heure', to_char(r.heure, 'HH24:MI'), 'statut', r.statut);
end $$;
-- état du compte pour l'appli : numéro vérifié par VIGIE, rendez-vous en attente
create or replace function public.vg_etat(p_compte uuid) returns json
language sql stable security definer set search_path = public as $$
  select json_build_object(
    'verifie', coalesce((select a.tel_verifie from prive.acces a where a.compte = p_compte), false),
    'rdv', (select count(*) from prive.rdv r where r.compte = p_compte and prive.rdv_vivant(r)),
    'horaires', exists (select 1 from prive.horaires h where h.compte = p_compte and h.jours <> '{}'::jsonb))
$$;
do $$ declare f text; begin
  foreach f in array array['vg_horaires(uuid)', 'vg_horaires_set(uuid, jsonb)', 'vg_rdv_liste(uuid)',
    'vg_rdv_confirmer(uuid, text, date, text, int)', 'vg_rdv_refuser(uuid, text)', 'vg_etat(uuid)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
    execute format('grant execute on function public.%s to service_role', f);
  end loop;
end $$;
revoke all on function prive.rdv_boutique(text), prive.rdv_libre(uuid, date, time, int, bigint), prive.rdv_plage(uuid, date), prive.rdv_vivant(prive.rdv) from public;
