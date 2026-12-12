-- =====================================================================
-- VIGIE 1.25 : sécurité des comptes et des catalogues (partie A)
-- À exécuter une fois dans Supabase (SQL Editor). Ne change aucune donnée
-- de boutique et ne coupe pas encore l'ancienne connexion : voir la partie B
-- (1.25_securite_B_verrou.sql), à lancer quand les appareils sont en 1.25.
-- =====================================================================
create extension if not exists pgcrypto with schema extensions;

-- Schéma privé : jamais exposé par l'API, lu seulement par les fonctions ci-dessous.
create schema if not exists prive;
revoke all on schema prive from public, anon, authenticated;

-- ---------- 1. Code de la boutique vérifié par le serveur, avec blocage ----------
-- verif = bcrypt de l'empreinte sha256('vigie|numéro|code') envoyée par l'appli.
create table if not exists prive.acces(
  compte uuid primary key references auth.users(id) on delete cascade,
  tel text not null unique check (tel ~ '^\d{8,15}$'),
  verif text not null,
  echecs int not null default 0,
  bloque_jusqu timestamptz,
  maj_le timestamptz not null default now());

-- Appareils de confiance : jeton aléatoire remis après la double vérification (empreinte ou SMS).
create table if not exists prive.appareils(
  id uuid primary key default gen_random_uuid(),
  compte uuid not null references auth.users(id) on delete cascade,
  jeton text not null unique,            -- sha256 du jeton, jamais le jeton lui-même
  nom text,
  cree_le timestamptz not null default now(),
  vu_le timestamptz not null default now());
create index if not exists appareils_compte on prive.appareils(compte, vu_le desc);

-- Empreintes (clés d'accès WebAuthn) : 3 au plus par boutique.
create table if not exists prive.empreintes(
  id text primary key,                   -- identifiant de la clé (base64url)
  compte uuid not null references auth.users(id) on delete cascade,
  cle bytea not null,                    -- clé publique (COSE) : ne permet pas de se connecter
  compteur bigint not null default 0,
  transports text[],
  nom text,
  cree_le timestamptz not null default now(),
  vu_le timestamptz);
create index if not exists empreintes_compte on prive.empreintes(compte);
create or replace function prive.empreintes_max() returns trigger language plpgsql as $$
begin
  if (select count(*) from prive.empreintes where compte = new.compte) >= 3 then
    raise exception 'max_empreintes' using errcode = 'P0001';
  end if;
  return new;
end $$;
drop trigger if exists empreintes_max on prive.empreintes;
create trigger empreintes_max before insert on prive.empreintes for each row execute function prive.empreintes_max();

-- Défis WebAuthn (usage unique, 5 minutes).
create table if not exists prive.defis(
  id uuid primary key default gen_random_uuid(),
  compte uuid references auth.users(id) on delete cascade,
  defi text not null,
  but text not null check (but in ('connexion','ajout')),
  expire_le timestamptz not null default now() + interval '5 minutes');

-- Codes SMS (bcrypt, 10 minutes, 5 essais).
create table if not exists prive.sms(
  id uuid primary key default gen_random_uuid(),
  tel text not null,
  but text not null check (but in ('creer','appareil')),
  code text not null,
  essais int not null default 0,
  utilise boolean not null default false,
  ip text,
  cree_le timestamptz not null default now(),
  expire_le timestamptz not null default now() + interval '10 minutes');
create index if not exists sms_tel on prive.sms(tel, cree_le desc);
create index if not exists sms_date on prive.sms(cree_le desc);

-- Réglages (plafond quotidien de SMS pour protéger le budget).
create table if not exists prive.reglages(cle text primary key, valeur text not null);
insert into prive.reglages values ('sms_par_jour','200') on conflict do nothing;

-- ---------- 2. Registre des catalogues : identifiant -> boutique -> numéro vérifié ----------
create table if not exists public.catalogues(
  id text primary key check (id ~ '^[a-z0-9]{12}$'),
  compte uuid not null references auth.users(id) on delete cascade,
  tel text not null,
  boutique text,
  bloque boolean not null default false,
  cree_le timestamptz not null default now());
alter table public.catalogues enable row level security;
drop policy if exists catalogues_lire_les_miens on public.catalogues;
create policy catalogues_lire_les_miens on public.catalogues for select to authenticated using (compte = auth.uid() or public.is_admin());
revoke all on public.catalogues from anon, authenticated;
grant select on public.catalogues to authenticated;

-- Lecture publique d'un seul catalogue : numéro et boutique seulement.
create or replace function public.catalogue_info(p_id text)
returns table(tel text, boutique text, bloque boolean)
language sql stable security definer set search_path = public as $$
  select c.tel, c.boutique, c.bloque from public.catalogues c where c.id = p_id and p_id ~ '^[a-z0-9]{12}$'
$$;
revoke all on function public.catalogue_info(text) from public;
grant execute on function public.catalogue_info(text) to anon, authenticated;

-- ---------- 3. Historique serveur des données (10 dernières versions par boutique) ----------
create table if not exists public.donnees_hist(
  n bigserial primary key,
  id uuid not null references auth.users(id) on delete cascade,
  rev int not null, sel text, blob text,
  le timestamptz not null default now());
create index if not exists donnees_hist_id on public.donnees_hist(id, n desc);
alter table public.donnees_hist enable row level security;
drop policy if exists hist_lire_le_mien on public.donnees_hist;
create policy hist_lire_le_mien on public.donnees_hist for select to authenticated using (id = auth.uid());
revoke all on public.donnees_hist from anon, authenticated;
grant select on public.donnees_hist to authenticated;
create or replace function public.donnees_garder() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.donnees_hist(id, rev, sel, blob) values (old.id, old.rev, old.sel, old.blob);
  delete from public.donnees_hist h where h.id = old.id and h.n not in
    (select n from public.donnees_hist where id = old.id order by n desc limit 10);
  return new;
end $$;
revoke all on function public.donnees_garder() from public, anon, authenticated;
drop trigger if exists donnees_garder on public.donnees;
create trigger donnees_garder before update on public.donnees for each row
  when (old.blob is distinct from new.blob) execute function public.donnees_garder();

-- ---------- 4. Fiche du compte : le numéro est celui du compte, pas celui déclaré ----------
create or replace function public.comptes_tel() returns trigger
language plpgsql security definer set search_path = public as $$
declare t text;
begin
  if tg_op = 'UPDATE' and new.id <> old.id then raise exception 'id'; end if;
  select a.tel into t from prive.acces a where a.compte = new.id;
  if t is null then
    select substring(u.email from '^t(\d{8,15})@comptes\.vigie\.app$') into t from auth.users u where u.id = new.id;
  end if;
  if t is not null then new.tel := t; end if;
  return new;
end $$;
revoke all on function public.comptes_tel() from public, anon, authenticated;
drop trigger if exists comptes_tel on public.comptes;
create trigger comptes_tel before insert or update on public.comptes for each row execute function public.comptes_tel();

-- ---------- 5. Droits inutiles retirés ----------
revoke truncate, references, trigger on all tables in schema public from anon, authenticated;
revoke execute on function public.is_admin() from public, anon;
grant execute on function public.is_admin() to authenticated;
do $$ begin
  if exists (select 1 from pg_proc where proname = 'rls_auto_enable' and pronamespace = 'public'::regnamespace) then
    execute 'revoke execute on function public.rls_auto_enable() from public, anon, authenticated';
  end if;
end $$;
-- Admin désigné par son identifiant (déjà dans la table admins), plus par l'adresse e-mail à l'inscription.
drop trigger if exists vigie_admin_auto on auth.users;
drop function if exists public.vigie_admin_auto();
-- Anciennes fonctions de comptage (l'appli 1.24 utilise vigie_ping3) : réservées aux comptes connectés.
do $$ begin
  if to_regprocedure('public.vigie_ping(uuid,text,text,text)') is not null then
    execute 'revoke execute on function public.vigie_ping(uuid,text,text,text) from public, anon'; end if;
  if to_regprocedure('public.vigie_ping2(uuid,text,text,text,text,text)') is not null then
    execute 'revoke execute on function public.vigie_ping2(uuid,text,text,text,text,text) from public, anon'; end if;
end $$;
-- vigie_ping3 : même comportement, plus un plafond de nouvelles installations par heure (contre le remplissage).
create or replace function public.vigie_ping3(p_id uuid, p_plat text, p_ver text, p_mode text, p_app text, p_sys text, p_btq text, p_sync boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.installs where id = p_id)
     and (select count(*) from public.installs where premier > now() - interval '1 hour') >= 120 then
    return;
  end if;
  insert into public.installs (id, plateforme, version, mode, compte, appareil, systeme, boutique, synchro)
  values (p_id, left(p_plat, 20), left(p_ver, 12), left(p_mode, 12), auth.uid(), left(p_app, 60), left(p_sys, 40),
          nullif(left(p_btq, 80), ''), coalesce(p_sync, false) and auth.uid() is not null)
  on conflict (id) do update set
    jours = public.installs.jours + case when public.installs.dernier::date < now()::date then 1 else 0 end,
    dernier = now(), version = left(p_ver, 12), mode = left(p_mode, 12), plateforme = left(p_plat, 20),
    appareil = left(p_app, 60), systeme = left(p_sys, 40),
    boutique = coalesce(nullif(left(p_btq, 80), ''), public.installs.boutique),
    synchro = coalesce(p_sync, false) and auth.uid() is not null,
    compte = coalesce(auth.uid(), public.installs.compte)
  where public.installs.dernier < now() - interval '5 minutes'
     or public.installs.appareil is distinct from left(p_app, 60)
     or public.installs.boutique is distinct from nullif(left(p_btq, 80), '')
     or public.installs.synchro is distinct from (coalesce(p_sync, false) and auth.uid() is not null)
     or (auth.uid() is not null and public.installs.compte is distinct from auth.uid());
end $$;

-- =====================================================================
-- 6. Fonctions appelées seulement par les fonctions serveur (clé secrète)
-- =====================================================================
create or replace function public.vg_sms_demande(p_tel text, p_but text, p_ip text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare c text; plafond int;
begin
  if p_tel !~ '^225\d{10}$' then return json_build_object('err','numero'); end if;
  if p_but = 'creer' and exists (select 1 from prive.acces where tel = p_tel) then return json_build_object('err','existe'); end if;
  if p_but = 'creer' and exists (select 1 from auth.users where email = 't'||p_tel||'@comptes.vigie.app') then return json_build_object('err','existe'); end if;
  if exists (select 1 from prive.sms where tel = p_tel and cree_le > now() - interval '60 seconds') then return json_build_object('err','attendre','reste',60); end if;
  if (select count(*) from prive.sms where tel = p_tel and cree_le > now() - interval '1 hour') >= 3
     or (select count(*) from prive.sms where tel = p_tel and cree_le > now() - interval '1 day') >= 6 then
    return json_build_object('err','trop'); end if;
  if p_ip is not null and (select count(*) from prive.sms where ip = p_ip and cree_le > now() - interval '1 hour') >= 10 then
    return json_build_object('err','trop'); end if;
  select valeur::int into plafond from prive.reglages where cle = 'sms_par_jour';
  if (select count(*) from prive.sms where cree_le > now() - interval '1 day') >= coalesce(plafond, 200) then
    return json_build_object('err','plafond'); end if;
  c := lpad(((('x'||encode(gen_random_bytes(4),'hex'))::bit(32)::bigint) % 1000000)::text, 6, '0');
  update prive.sms set utilise = true where tel = p_tel and but = p_but and not utilise;
  insert into prive.sms(tel, but, code, ip) values (p_tel, p_but, crypt(c, gen_salt('bf', 8)), p_ip);
  return json_build_object('code', c);
end $$;

-- Vérifie un code SMS. Renvoie ok, faux, expire ou trop (après 5 erreurs, il faut un nouveau code).
create or replace function public.vg_sms_verif(p_tel text, p_but text, p_code text)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare r prive.sms%rowtype;
begin
  select * into r from prive.sms where tel = p_tel and but = p_but and not utilise order by cree_le desc limit 1 for update;
  if not found then return 'expire'; end if;
  if r.expire_le < now() then update prive.sms set utilise = true where id = r.id; return 'expire'; end if;
  if r.essais >= 5 then update prive.sms set utilise = true where id = r.id; return 'trop'; end if;
  if p_code ~ '^\d{6}$' and crypt(p_code, r.code) = r.code then
    update prive.sms set utilise = true where id = r.id; return 'ok';
  end if;
  update prive.sms set essais = essais + 1, utilise = (essais + 1 >= 5) where id = r.id;
  return 'faux';
end $$;

-- Enregistre le code d'une boutique qui vient d'être créée.
create or replace function public.vg_acces_creer(p_compte uuid, p_tel text, p_pw text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_pw !~ '^[0-9a-f]{64}$' then raise exception 'pw'; end if;
  insert into prive.acces(compte, tel, verif) values (p_compte, p_tel, crypt(p_pw, gen_salt('bf', 10)));
end $$;

-- Vérifie numéro + code (et l'appareil de confiance s'il est fourni). Blocage côté serveur :
-- appareil inconnu : 5 erreurs -> 15 min, puis le double à chaque erreur (24 h au plus) ;
-- appareil de confiance : il n'est pas bloqué par les erreurs des autres, mais 20 erreurs le bloquent aussi.
create or replace function public.vg_connexion(p_tel text, p_pw text, p_jeton text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare a prive.acces%rowtype; confiance boolean := false; ok boolean; att interval;
begin
  select * into a from prive.acces where tel = p_tel for update;
  if not found then
    perform pg_sleep(0.2);
    return json_build_object('err','inconnu');
  end if;
  if p_jeton ~ '^[0-9a-f]{64}$' then
    update prive.appareils set vu_le = now()
      where compte = a.compte and jeton = encode(digest(p_jeton,'sha256'),'hex') returning true into confiance;
    confiance := coalesce(confiance, false);
  end if;
  if a.bloque_jusqu > now() and (not confiance or a.echecs >= 20) then
    return json_build_object('err','bloque','reste', ceil(extract(epoch from a.bloque_jusqu - now())));
  end if;
  ok := p_pw ~ '^[0-9a-f]{64}$' and crypt(p_pw, a.verif) = a.verif;
  if not ok then
    a.echecs := a.echecs + 1;
    if a.echecs >= 5 then
      att := least(interval '15 minutes' * power(2, a.echecs - 5), interval '24 hours');
      update prive.acces set echecs = a.echecs, bloque_jusqu = now() + att, maj_le = now() where compte = a.compte;
      return json_build_object('err','faux','echecs',a.echecs,'reste',ceil(extract(epoch from att)));
    end if;
    update prive.acces set echecs = a.echecs, maj_le = now() where compte = a.compte;
    return json_build_object('err','faux','echecs',a.echecs);
  end if;
  update prive.acces set echecs = 0, bloque_jusqu = null, maj_le = now() where compte = a.compte;
  return json_build_object('compte', a.compte, 'confiance', confiance,
    'empreintes', (select count(*) from prive.empreintes where compte = a.compte));
end $$;

-- Nouveau jeton d'appareil de confiance (10 appareils au plus : les plus anciens sortent).
create or replace function public.vg_appareil_nouveau(p_compte uuid, p_nom text)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare j text := encode(gen_random_bytes(32),'hex');
begin
  insert into prive.appareils(compte, jeton, nom) values (p_compte, encode(digest(j,'sha256'),'hex'), left(p_nom, 60));
  delete from prive.appareils where compte = p_compte and id not in
    (select id from prive.appareils where compte = p_compte order by vu_le desc limit 10);
  return j;
end $$;

-- Changement du code de la boutique (appelé après vérification de l'ancien code).
create or replace function public.vg_acces_changer(p_compte uuid, p_pw text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_pw !~ '^[0-9a-f]{64}$' then raise exception 'pw'; end if;
  update prive.acces set verif = crypt(p_pw, gen_salt('bf', 10)), echecs = 0, bloque_jusqu = null, maj_le = now() where compte = p_compte;
end $$;

create or replace function public.vg_defi_creer(p_compte uuid, p_defi text, p_but text)
returns uuid language plpgsql security definer set search_path = public as $$
declare i uuid;
begin
  delete from prive.defis where expire_le < now();
  insert into prive.defis(compte, defi, but) values (p_compte, p_defi, p_but) returning id into i;
  return i;
end $$;

create or replace function public.vg_defi_prendre(p_id uuid, p_compte uuid, p_but text)
returns text language plpgsql security definer set search_path = public as $$
declare d text;
begin
  delete from prive.defis where id = p_id and compte = p_compte and but = p_but and expire_le > now() returning defi into d;
  return d;
end $$;

create or replace function public.vg_empreintes(p_compte uuid)
returns table(id text, cle text, compteur bigint, transports text[], nom text, cree_le timestamptz, vu_le timestamptz)
language sql stable security definer set search_path = public as $$
  select e.id, encode(e.cle,'base64'), e.compteur, e.transports, e.nom, e.cree_le, e.vu_le
  from prive.empreintes e where e.compte = p_compte order by e.cree_le
$$;

create or replace function public.vg_empreinte_ajouter(p_compte uuid, p_id text, p_cle text, p_compteur bigint, p_transports text[], p_nom text)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into prive.empreintes(id, compte, cle, compteur, transports, nom)
  values (p_id, p_compte, decode(p_cle,'base64'), p_compteur, p_transports, left(p_nom, 60));
end $$;

create or replace function public.vg_empreinte_vue(p_id text, p_compte uuid, p_compteur bigint)
returns void language sql security definer set search_path = public as $$
  update prive.empreintes set compteur = greatest(compteur, p_compteur), vu_le = now() where id = p_id and compte = p_compte
$$;

create or replace function public.vg_empreinte_retirer(p_id text, p_compte uuid)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  delete from prive.empreintes where id = p_id and compte = p_compte;
  return found;
end $$;

-- Réserve un identifiant de catalogue pour une boutique. Faux si un autre compte l'a déjà.
create or replace function public.vg_catalogue_reserver(p_compte uuid, p_id text)
returns boolean language plpgsql security definer set search_path = public as $$
declare t text; b text; c uuid;
begin
  if p_id !~ '^[a-z0-9]{12}$' then return false; end if;
  select compte into c from public.catalogues where id = p_id;
  if found then return c = p_compte; end if;
  select tel into t from prive.acces where compte = p_compte;
  if t is null then return false; end if;
  select boutique into b from public.comptes where id = p_compte;
  insert into public.catalogues(id, compte, tel, boutique) values (p_id, p_compte, t, left(b, 80));
  return true;
end $$;

create or replace function public.vg_tel(p_compte uuid)
returns text language sql stable security definer set search_path = public as $$
  select tel from prive.acces where compte = p_compte
$$;

do $$ declare f text; begin
  foreach f in array array[
    'vg_sms_demande(text,text,text)','vg_sms_verif(text,text,text)','vg_acces_creer(uuid,text,text)',
    'vg_connexion(text,text,text)','vg_appareil_nouveau(uuid,text)','vg_acces_changer(uuid,text)',
    'vg_defi_creer(uuid,text,text)','vg_defi_prendre(uuid,uuid,text)','vg_empreintes(uuid)',
    'vg_empreinte_ajouter(uuid,text,text,bigint,text[],text)','vg_empreinte_vue(text,uuid,bigint)',
    'vg_empreinte_retirer(text,uuid)','vg_catalogue_reserver(uuid,text)','vg_tel(uuid)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
    execute format('grant execute on function public.%s to service_role', f);
  end loop;
end $$;

-- ---------- 7. Comptes déjà créés : leur code actuel devient le code vérifié par le serveur ----------
-- (le mot de passe Supabase de ces comptes était déjà sha256('vigie|numéro|code') : on reprend sa forme chiffrée)
insert into prive.acces(compte, tel, verif)
select u.id, substring(u.email from '^t(\d{8,15})@comptes\.vigie\.app$'), u.encrypted_password
from auth.users u
where u.email ~ '^t\d{8,15}@comptes\.vigie\.app$' and u.encrypted_password like '$2%'
on conflict do nothing;
