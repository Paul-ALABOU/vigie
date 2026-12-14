-- VIGIE 1.38 : « Code oublié ? » sur l'écran Se connecter (sans SMS, sans frais)
--
-- Le commerçant qui a oublié son code personnel (6 chiffres) prouve que la boutique est à lui avec :
--   - sa clé de secours (12 lettres et chiffres), ou
--   - un code de déblocage à 8 chiffres que VIGIE lui envoie par WhatsApp, sur le numéro de la boutique
--     (demande faite depuis l'appli : elle arrive dans la rubrique Tâches du back office).
-- Il choisit alors un nouveau code. Tout est vérifié ici, côté serveur :
--   - le blocage après 5 erreurs est vérifié AVANT d'essayer la preuve (15 min, puis plus long) ;
--   - la clé de secours et le code de déblocage ne servent qu'une fois ;
--   - tous les appareils de confiance et toutes les sessions ouvertes sont retirés ;
--   - une boutique en « Inactif » ne peut pas changer de code.
-- Les ventes, clients et articles sont chiffrés avec l'ancien code : personne ne peut les lire sans lui,
-- pas même VIGIE. Ils sont mis de côté 90 jours (prive.donnees_oubli), au cas où l'ancien code reviendrait.
-- La boutique (numéro VG-, nom, catalogues, formules, statut) reste.

-- ---------- 1. Tables ----------
create table if not exists prive.donnees_oubli (
  n bigserial primary key,
  compte uuid not null,
  rev int, sel text, blob text,
  source text not null default 'courant',          -- 'courant' (dernière version) ou 'historique'
  le timestamptz not null default now());
create index if not exists donnees_oubli_compte on prive.donnees_oubli(compte, le desc);

create table if not exists prive.codes_oublies (
  n bigserial primary key,
  compte uuid not null,
  tel text not null,
  moyen text not null,                              -- 'secours' ou 'deblocage'
  donnees boolean not null default false,           -- des données chiffrées ont été mises de côté
  ip text,
  le timestamptz not null default now());
create index if not exists codes_oublies_le on prive.codes_oublies(le desc);

-- demandes « code oublié » faites depuis l'écran de connexion (sans être connecté) : limite par adresse
create table if not exists prive.oubli_ip (ip text not null, le timestamptz not null default now());
create index if not exists oubli_ip_le on prive.oubli_ip(ip, le desc);

revoke all on prive.donnees_oubli, prive.codes_oublies, prive.oubli_ip from public, anon, authenticated;
revoke all on sequence prive.donnees_oubli_n_seq, prive.codes_oublies_n_seq from public, anon, authenticated;

-- ---------- 2. Demander un code à VIGIE (depuis l'écran « Code oublié ») ----------
-- Répond toujours 'ok' (même si le numéro n'a pas de boutique) : on ne révèle pas quels numéros ont un compte.
-- Le code n'est jamais renvoyé ici : un manager le crée dans Tâches et l'envoie par WhatsApp au numéro de la boutique.
create or replace function public.vg_oubli_demande(p_tel text, p_ip text)
returns text language plpgsql security definer set search_path = public as $$
declare c uuid;
begin
  if p_tel !~ '^225\d{10}$' then return 'donnees'; end if;
  delete from prive.oubli_ip where le < now() - interval '1 day';
  if p_ip is not null and (select count(*) from prive.oubli_ip where ip = p_ip and le > now() - interval '1 hour') >= 5 then
    return 'trop';
  end if;
  insert into prive.oubli_ip(ip) values (coalesce(p_ip, '?'));
  select compte into c from prive.acces where tel = p_tel;
  if c is null or public.vg_statut(c) = 'inactif' then return 'ok'; end if;
  -- une seule demande « code oublié » ouverte à la fois par boutique
  if exists (select 1 from prive.demandes where compte = c and rubrique = 'acces' and statut <> 'fait'
             and message like 'Code oublié%') then return 'ok'; end if;
  perform public.vg_demande_creer(c, 'acces',
    'Code oublié : demande faite depuis l''écran Se connecter. Envoyez un code de déblocage par WhatsApp au numéro de la boutique, et seulement à lui.');
  return 'ok';
end $$;

-- ---------- 3. Changer le code avec une preuve ----------
create or replace function public.vg_code_oublie(p_tel text, p_etape text, p_preuve text, p_pw text, p_ip text)
returns json language plpgsql security definer set search_path = public as $$
declare a prive.acces%rowtype; v json; reste int; arch int := 0;
begin
  if p_tel !~ '^225\d{10}$' or p_pw !~ '^[0-9a-f]{64}$' or p_etape not in ('secours', 'deblocage') then
    return json_build_object('err', 'donnees');
  end if;
  select * into a from prive.acces where tel = p_tel for update;
  if not found then return json_build_object('err', 'inconnu'); end if;
  if public.vg_statut(a.compte) = 'inactif' then return json_build_object('err', 'inactif'); end if;
  -- blocage après 5 erreurs : vérifié avant d'essayer la preuve
  if a.bloque_jusqu is not null and a.bloque_jusqu > now() then
    reste := ceil(extract(epoch from a.bloque_jusqu - now()));
    return json_build_object('err', 'bloque', 'reste', reste, 'echecs', a.echecs);
  end if;
  v := case p_etape when 'secours' then public.vg_secours_verif(a.compte, p_preuve)
                    else public.vg_deblocage_verif(a.compte, p_preuve) end;
  if coalesce((v->>'ok')::boolean, false) is not true then
    return (v::jsonb || jsonb_build_object('err', case when v->>'reste' is not null then 'bloque'
                                                       when p_etape = 'secours' then 'secours_faux' else 'deblocage_faux' end))::json;
  end if;
  -- nouveau code (remet aussi les erreurs à zéro)
  perform public.vg_acces_changer(a.compte, p_pw);
  -- plus aucun appareil de confiance, plus aucune session ouverte, plus de code de déblocage en attente
  delete from prive.appareils where compte = a.compte;
  delete from prive.deblocages where compte = a.compte;
  delete from auth.sessions where user_id = a.compte;
  -- données chiffrées avec l'ancien code : mises de côté 90 jours, puis effacées
  delete from prive.donnees_oubli where le < now() - interval '90 days';
  insert into prive.donnees_oubli(compte, rev, sel, blob, source)
    select id, rev, sel, blob, 'courant' from public.donnees where id = a.compte and blob is not null;
  get diagnostics arch = row_count;
  insert into prive.donnees_oubli(compte, rev, sel, blob, source, le)
    select id, rev, sel, blob, 'historique', le from public.donnees_hist where id = a.compte;
  delete from public.donnees_hist where id = a.compte;
  delete from public.donnees where id = a.compte;
  insert into prive.codes_oublies(compte, tel, moyen, donnees, ip) values (a.compte, a.tel, p_etape, arch > 0, p_ip);
  -- la demande « code oublié » ouverte, s'il y en a une, est close
  update prive.demandes set statut = 'fait', maj_le = now(),
         reponse = coalesce(reponse, 'Nouveau code choisi dans l''appli.')
   where compte = a.compte and rubrique = 'acces' and statut <> 'fait' and message like 'Code oublié%';
  return json_build_object('ok', true, 'compte', a.compte, 'donnees', arch > 0);
end $$;

revoke all on function public.vg_oubli_demande(text, text), public.vg_code_oublie(text, text, text, text, text) from public, anon, authenticated;
grant execute on function public.vg_oubli_demande(text, text), public.vg_code_oublie(text, text, text, text, text) to service_role;

-- ---------- 4. Back office : codes changés (manager et chef d'agence) ----------
create or replace function public.admin_codes_oublies(p_q text default '')
returns table(le timestamptz, client text, boutique text, tel text, moyen text, donnees boolean)
language plpgsql stable security definer set search_path = public as $$
declare q text := lower(btrim(coalesce(p_q, '')));
begin
  perform public.admin_exiger(2);
  return query select o.le, a.serie, co.boutique, o.tel, o.moyen, o.donnees
    from prive.codes_oublies o left join prive.acces a on a.compte = o.compte left join public.comptes co on co.id = o.compte
   where q = '' or lower(concat_ws(' ', a.serie, co.boutique, o.tel)) like '%' || q || '%'
   order by o.le desc limit 300;
end $$;
revoke all on function public.admin_codes_oublies(text) from public, anon;
grant execute on function public.admin_codes_oublies(text) to authenticated;
