-- =====================================================================
-- VIGIE 1.32 : correctifs de l'audit de sécurité du 13 déc. 2026
-- (la partie B de la 1.25, ancienne connexion coupée, a été posée le 13 déc. à 0 h 21)
-- 1. Badge « Numéro vérifié » : l'agent tape le numéro qui a envoyé le message WhatsApp,
--    le serveur le compare au numéro de la boutique ; validation réservée au manager et au chef d'agence.
-- 2. Référence Wave : une même référence ne peut servir qu'à un seul catalogue (en attente ou payé).
-- 3. Blocage après erreurs de code : au plus 1 heure (au lieu de 24 h) pour limiter le blocage par malveillance.
-- 4. Rendez-vous : au plus 10 demandes par jour depuis une même adresse internet (en plus des limites existantes).
-- 5. Pages Cloudinary des catalogues supprimés : effacées par le serveur, sans attendre l'appli du vendeur.
-- 6. Réglages techniques : search_path figé sur 6 fonctions.
-- =====================================================================

-- 1. Validation du numéro par le back office
drop function if exists public.admin_verif_valider(text, text);
create or replace function public.admin_verif_valider(p_tel text, p_code text, p_expediteur text)
returns text language plpgsql security definer set search_path = public as $$
declare c uuid; e text := regexp_replace(coalesce(p_expediteur, ''), '\D', '', 'g');
begin
  perform public.admin_exiger(2);
  if e like '00%' then e := substr(e, 3); end if;
  if length(e) = 10 then e := '225' || e; end if;
  select v.compte into c from prive.verifs v join prive.acces a on a.compte = v.compte
    where a.tel = p_tel and upper(v.code) = upper(trim(coalesce(p_code, '')));
  if c is null then return 'introuvable'; end if;
  if e <> p_tel then
    perform public.admin_noter('verification_refusee', p_tel || ' · message venu du ' || coalesce(nullif(e, ''), '?'));
    return 'expediteur';
  end if;
  update prive.acces set tel_verifie = true, verifie_le = now() where compte = c;
  delete from prive.verifs where compte = c;
  perform public.admin_noter('numero_valide', p_tel);
  return 'ok';
end $$;
revoke all on function public.admin_verif_valider(text, text, text) from public, anon;
grant execute on function public.admin_verif_valider(text, text, text) to authenticated;

-- 2. Référence Wave unique
-- comparée sans tirets, points ni espaces : « ABC-123 » et « abc 123 » sont la même référence
create unique index if not exists catalogues_wave_ref_unique
  on public.catalogues ((regexp_replace(wave_ref, '[^A-Z0-9]', '', 'g')))
  where wave_ref is not null and statut in ('declare', 'paye');
create or replace function public.vg_catalogue_declarer(p_compte uuid, p_id text, p_ref text)
returns json language plpgsql security definer set search_path = public as $$
declare c public.catalogues;
        v_ref text := nullif(left(regexp_replace(upper(coalesce(p_ref, '')), '[^A-Z0-9.-]', '', 'g'), 30), '');
begin
  select * into c from public.catalogues where id = p_id and compte = p_compte for update;
  if not found then return json_build_object('err', 'identifiant'); end if;
  if c.statut not in ('a_payer', 'refuse') then return prive.etat(c); end if;
  if (select count(*) from public.catalogues where compte = p_compte and statut = 'declare') >= 10 then
    return json_build_object('err', 'limite');
  end if;
  if v_ref is not null and exists (select 1 from public.catalogues
       where regexp_replace(wave_ref, '[^A-Z0-9]', '', 'g') = regexp_replace(v_ref, '[^A-Z0-9]', '', 'g')
         and id <> p_id and statut in ('declare', 'paye')) then
    return json_build_object('err', 'ref_utilisee');
  end if;
  update public.catalogues set statut = 'declare', declare_le = now(), motif = null, maj_le = now(), wave_ref = v_ref
   where id = p_id returning * into c;
  return prive.etat(c);
end $$;

-- 3. Blocage : 15 min, 30 min, puis 1 heure au plus
create or replace function prive.echec(p_compte uuid)
returns json language plpgsql security definer set search_path = public as $$
declare n int; att interval;
begin
  update prive.acces set echecs = echecs + 1, maj_le = now() where compte = p_compte returning echecs into n;
  if n >= 5 then
    att := least(interval '15 minutes' * power(2, least(n - 5, 10)), interval '1 hour');
    update prive.acces set bloque_jusqu = now() + att where compte = p_compte;
    return json_build_object('err','faux','echecs',n,'reste',ceil(extract(epoch from att)));
  end if;
  return json_build_object('err','faux','echecs',n);
end $$;

-- 4. Rendez-vous : limite par adresse internet (adresse donnée par Cloudflare, effacée avec la demande)
alter table prive.rdv add column if not exists ip text;
create or replace function public.rdv_demander(p_id text, p_nom text, p_tel text, p_modeles jsonb, p_jour date, p_heure text)
returns json language plpgsql security definer set search_path = public as $$
declare v_c uuid := prive.rdv_boutique(p_id); v_now timestamp := prive.rdv_maintenant(); v_p record;
        v_nom text := left(regexp_replace(trim(coalesce(p_nom, '')), '[\x00-\x1f<>]', '', 'g'), 60);
        v_tel text := regexp_replace(coalesce(p_tel, ''), '\D', '', 'g'); v_h time; v_m jsonb := '[]'::jsonb; e jsonb; v_id bigint; v_ref text; v_code text;
        v_hd json; v_ip text;
begin
  begin v_hd := nullif(current_setting('request.headers', true), '')::json; exception when others then v_hd := null; end;
  v_ip := left(coalesce(v_hd ->> 'cf-connecting-ip', v_hd ->> 'x-real-ip'), 64);
  if v_c is null then return json_build_object('err', 'indisponible'); end if;
  if length(v_nom) < 2 then return json_build_object('err', 'nom'); end if;
  if length(v_tel) = 10 then v_tel := '225' || v_tel; end if;
  if v_tel !~ '^\d{8,15}$' then return json_build_object('err', 'tel'); end if;
  if coalesce(p_heure, '') !~ '^([01]\d|2[0-3]):[0-5]\d$' then return json_build_object('err', 'heure'); end if;
  v_h := p_heure::time;
  if p_jour is null or p_jour < v_now::date or p_jour > v_now::date + 60 or (p_jour + v_h) <= v_now + interval '30 minutes' then
    return json_build_object('err', 'date');
  end if;
  if jsonb_typeof(p_modeles) <> 'array' or jsonb_array_length(p_modeles) = 0 then return json_build_object('err', 'modeles'); end if;
  for e in select * from jsonb_array_elements(p_modeles) limit 20 loop
    if jsonb_typeof(e) <> 'object' or coalesce(e ->> 'f', '') !~ '^REF-\d{3,5}$' then return json_build_object('err', 'modeles'); end if;
    v_m := v_m || jsonb_build_object('f', e ->> 'f', 'n', left(regexp_replace(coalesce(e ->> 'n', e ->> 'f'), '[\x00-\x1f<>]', '', 'g'), 60),
                                     'p', case when (e ->> 'p') ~ '^\d{1,9}$' then (e ->> 'p')::int end);
  end loop;
  select * into v_p from prive.rdv_plage(v_c, p_jour);
  if v_p.de is null or v_h < v_p.de or v_h + interval '30 minutes' > v_p.a or v_h + interval '30 minutes' < v_h
     or mod((extract(epoch from (v_h - v_p.de)) / 60)::int, 30) <> 0 then
    return json_build_object('err', 'ferme');
  end if;
  if (select count(*) from prive.rdv r where r.compte = v_c and r.client_tel = v_tel and prive.rdv_vivant(r)) >= 2 then
    return json_build_object('err', 'trop_attente');
  end if;
  if (select count(*) from prive.rdv where client_tel = v_tel and cree_le > now() - interval '1 day') >= 5
     or (select count(*) from prive.rdv where compte = v_c and cree_le > now() - interval '1 day') >= 30
     or (v_ip is not null and (select count(*) from prive.rdv where ip = v_ip and cree_le > now() - interval '1 day') >= 10) then
    return json_build_object('err', 'trop');
  end if;
  perform pg_advisory_xact_lock(hashtextextended(v_c::text || p_jour::text, 0));
  if not prive.rdv_libre(v_c, p_jour, v_h, 30, null) then return json_build_object('err', 'pris'); end if;
  v_id := nextval('prive.rdv_seq'); v_ref := 'RDV-' || lpad(v_id::text, 6, '0');
  insert into prive.rdv (id, ref, compte, catalogue, client_nom, client_tel, modeles, jour, heure, ip)
    values (v_id, v_ref, v_c, p_id, v_nom, v_tel, v_m, p_jour, v_h, v_ip) returning code into v_code;
  return json_build_object('ref', v_ref, 'code', v_code, 'jour', p_jour, 'heure', to_char(v_h, 'HH24:MI'));
end $$;
create index if not exists rdv_ip_cree on prive.rdv (ip, cree_le) where ip is not null;

-- 5. Pages Cloudinary des catalogues supprimés : lot réservé par le serveur (fonction « catalogue »)
alter table public.catalogues add column if not exists pages_effacees_le timestamptz;
create or replace function public.vg_purge_lot(p_n int default 3)
returns setof text language plpgsql security definer set search_path = public as $$
declare c public.catalogues;
begin
  for c in select * from public.catalogues k
           where k.pages_effacees_le is null and prive.cat_etat(k) = 'supprime'
           order by k.cree_le limit least(greatest(coalesce(p_n, 3), 1), 10) for update skip locked loop
    update public.catalogues set supprime_le = coalesce(supprime_le, now()), pages_effacees_le = now(), maj_le = now() where id = c.id;
    return next c.id;
  end loop;
end $$;
create or replace function public.vg_purge_rate(p_id text)
returns void language sql security definer set search_path = public as $$
  update public.catalogues set pages_effacees_le = null where id = p_id;
$$;
create or replace function public.vg_pages_effacees(p_id text)
returns void language sql security definer set search_path = public as $$
  update public.catalogues set pages_effacees_le = now() where id = p_id and supprime_le is not null;
$$;
revoke all on function public.vg_purge_lot(int), public.vg_purge_rate(text), public.vg_pages_effacees(text) from public, anon, authenticated;
grant execute on function public.vg_purge_lot(int), public.vg_purge_rate(text), public.vg_pages_effacees(text) to service_role;

-- 6. search_path figé
alter function public.vg_niveau_role(text) set search_path = pg_catalog, public;
alter function prive.empreintes_max() set search_path = pg_catalog, public;
alter function prive.journal_fige() set search_path = pg_catalog, public;
alter function prive.rdv_type(text) set search_path = pg_catalog, public;
alter function prive.rdv_maintenant() set search_path = pg_catalog, public;
alter function prive.rdv_vivant(prive.rdv) set search_path = pg_catalog, public;
