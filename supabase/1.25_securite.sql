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
  tel_verifie boolean not null default false,   -- numéro confirmé par un message WhatsApp envoyé depuis ce numéro
  verifie_le timestamptz,
  secours text,                                 -- bcrypt de la clé de secours (montrée une seule fois au commerçant)
  maj_le timestamptz not null default now());

-- Appareils de confiance : jeton aléatoire remis après la double vérification (empreinte, clé de secours ou code de déblocage).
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

-- Vérification gratuite du numéro : le commerçant envoie un code par WhatsApp depuis son numéro au numéro
-- de vérification de VIGIE ; l'administrateur voit le numéro d'envoi et valide (aucun SMS payant).
create table if not exists prive.verifs(
  compte uuid primary key references auth.users(id) on delete cascade,
  code text not null,
  cree_le timestamptz not null default now());

-- Codes de déblocage donnés par l'administrateur (clé de secours perdue) : bcrypt, 30 minutes, usage unique.
create table if not exists prive.deblocages(
  compte uuid primary key references auth.users(id) on delete cascade,
  code text not null,
  par uuid,
  expire_le timestamptz not null default now() + interval '30 minutes');

-- Créations de comptes (limite par connexion et par jour, contre le remplissage).
create table if not exists prive.creations(ip text, cree_le timestamptz not null default now());
create index if not exists creations_date on prive.creations(cree_le desc);

-- Réglages : numéro WhatsApp de vérification (rempli par l'administrateur), plafond de créations par jour.
create table if not exists prive.reglages(cle text primary key, valeur text not null);
insert into prive.reglages values ('comptes_par_jour','100') on conflict do nothing;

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

-- Lecture publique d'un seul catalogue : numéro, boutique et numéro vérifié ou non.
drop function if exists public.catalogue_info(text);
create or replace function public.catalogue_info(p_id text)
returns table(tel text, boutique text, bloque boolean, verifie boolean)
language sql stable security definer set search_path = public as $$
  select c.tel, c.boutique, c.bloque, coalesce(a.tel_verifie and a.tel = c.tel, false)
  from public.catalogues c left join prive.acces a on a.compte = c.compte
  where c.id = p_id and p_id ~ '^[a-z0-9]{12}$'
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
-- Limite les créations de comptes : 5 par heure par connexion, plafond quotidien (réglage comptes_par_jour).
create or replace function public.vg_creation_ok(p_ip text)
returns text language plpgsql security definer set search_path = public as $$
declare plafond int;
begin
  if p_ip is not null and (select count(*) from prive.creations where ip = p_ip and cree_le > now() - interval '1 hour') >= 5 then
    return 'trop'; end if;
  select valeur::int into plafond from prive.reglages where cle = 'comptes_par_jour';
  if (select count(*) from prive.creations where cree_le > now() - interval '1 day') >= coalesce(plafond, 100) then
    return 'plafond'; end if;
  delete from prive.creations where cree_le < now() - interval '2 days';
  insert into prive.creations(ip) values (p_ip);
  return 'ok';
end $$;

-- Erreur sur le code, la clé de secours ou le code de déblocage : même compteur et même blocage.
create or replace function prive.echec(p_compte uuid) returns json
language plpgsql security definer set search_path = public as $$
declare n int; att interval;
begin
  update prive.acces set echecs = echecs + 1, maj_le = now() where compte = p_compte returning echecs into n;
  if n >= 5 then
    att := least(interval '15 minutes' * power(2, n - 5), interval '24 hours');
    update prive.acces set bloque_jusqu = now() + att where compte = p_compte;
    return json_build_object('err','faux','echecs',n,'reste',ceil(extract(epoch from att)));
  end if;
  return json_build_object('err','faux','echecs',n);
end $$;
revoke all on function prive.echec(uuid) from public, anon, authenticated;

create or replace function prive.cle_aleatoire() returns text language plpgsql volatile set search_path = public, extensions as $$
declare al text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; b bytea := gen_random_bytes(12); r text := ''; i int;
begin
  for i in 0..11 loop r := r || substr(al, (get_byte(b, i) % 31) + 1, 1); if i in (3,7) then r := r || '-'; end if; end loop;
  return r;
end $$;
revoke all on function prive.cle_aleatoire() from public, anon, authenticated;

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
      perform pg_sleep(0.2);
      return json_build_object('err','faux','echecs',a.echecs,'reste',ceil(extract(epoch from att)));
    end if;
    update prive.acces set echecs = a.echecs, maj_le = now() where compte = a.compte;
    return json_build_object('err','faux','echecs',a.echecs);
  end if;
  -- appareil inconnu : le compteur reste tel quel jusqu'à la seconde vérification (sinon on pourrait
  -- deviner la clé de secours sans fin en redonnant le bon code entre deux essais)
  if confiance then update prive.acces set echecs = 0, bloque_jusqu = null, maj_le = now() where compte = a.compte; end if;
  return json_build_object('compte', a.compte, 'confiance', confiance, 'secours', a.secours is not null,
    'verifie', a.tel_verifie, 'empreintes', (select count(*) from prive.empreintes where compte = a.compte));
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

-- Seconde vérification réussie (empreinte, clé, déblocage) : le compteur repart à zéro.
create or replace function public.vg_succes(p_compte uuid)
returns void language sql security definer set search_path = public as $$
  update prive.acces set echecs = 0, bloque_jusqu = null, maj_le = now() where compte = p_compte
$$;

-- Nouvelle clé de secours (l'ancienne ne marche plus). Renvoyée une seule fois, gardée chiffrée (bcrypt).
create or replace function public.vg_secours_nouvelle(p_compte uuid)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare k text := prive.cle_aleatoire();
begin
  update prive.acces set secours = crypt(replace(k,'-',''), gen_salt('bf', 10)), maj_le = now() where compte = p_compte;
  if not found then raise exception 'compte'; end if;
  return k;
end $$;

-- Clé de secours sur un nouvel appareil : bonne -> usée (une nouvelle est remise) ; fausse -> compte comme une erreur.
create or replace function public.vg_secours_verif(p_compte uuid, p_cle text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare h text; k text := upper(regexp_replace(coalesce(p_cle,''), '[^A-Za-z0-9]', '', 'g'));
begin
  select secours into h from prive.acces where compte = p_compte for update;
  if h is not null and length(k) = 12 and crypt(k, h) = h then
    update prive.acces set secours = null where compte = p_compte;
    return json_build_object('ok', true);
  end if;
  return prive.echec(p_compte);
end $$;

-- Code de déblocage (8 chiffres, 30 minutes, usage unique), même compteur d'erreurs.
create or replace function public.vg_deblocage_verif(p_compte uuid, p_code text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare d prive.deblocages%rowtype;
begin
  select * into d from prive.deblocages where compte = p_compte for update;
  if found and d.expire_le > now() and p_code ~ '^\d{8}$' and crypt(p_code, d.code) = d.code then
    delete from prive.deblocages where compte = p_compte;
    return json_build_object('ok', true);
  end if;
  return prive.echec(p_compte);
end $$;

-- Demande de vérification du numéro : code à envoyer par WhatsApp au numéro de vérification de VIGIE.
create or replace function public.vg_verif_demande(p_compte uuid)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare a prive.acces%rowtype; c text; w text;
begin
  select * into a from prive.acces where compte = p_compte;
  if not found then return json_build_object('err','compte'); end if;
  if a.tel_verifie then return json_build_object('verifie', true, 'le', a.verifie_le); end if;
  select valeur into w from prive.reglages where cle = 'whatsapp_verif';
  select code into c from prive.verifs where compte = p_compte;
  if c is null then
    c := 'VIGIE-' || substr(replace(prive.cle_aleatoire(),'-',''), 1, 6);
    insert into prive.verifs(compte, code) values (p_compte, c);
  end if;
  return json_build_object('verifie', false, 'code', c, 'whatsapp', w, 'tel', a.tel);
end $$;

create or replace function public.vg_tel(p_compte uuid)
returns text language sql stable security definer set search_path = public as $$
  select tel from prive.acces where compte = p_compte
$$;

do $$ declare f text; begin
  foreach f in array array[
    'vg_creation_ok(text)','vg_succes(uuid)','vg_secours_nouvelle(uuid)','vg_secours_verif(uuid,text)',
    'vg_deblocage_verif(uuid,text)','vg_verif_demande(uuid)','vg_acces_creer(uuid,text,text)',
    'vg_connexion(text,text,text)','vg_appareil_nouveau(uuid,text)','vg_acces_changer(uuid,text)',
    'vg_defi_creer(uuid,text,text)','vg_defi_prendre(uuid,uuid,text)','vg_empreintes(uuid)',
    'vg_empreinte_ajouter(uuid,text,text,bigint,text[],text)','vg_empreinte_vue(text,uuid,bigint)',
    'vg_empreinte_retirer(text,uuid)','vg_catalogue_reserver(uuid,text)','vg_tel(uuid)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
    execute format('grant execute on function public.%s to service_role', f);
  end loop;
end $$;

-- ---------- Administration (page admin) : réservé aux comptes de la table admins ----------
create or replace function public.admin_verifs()
returns table(tel text, boutique text, code text, cree_le timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin'; end if;
  return query select a.tel, c.boutique, v.code, v.cree_le
    from prive.verifs v join prive.acces a on a.compte = v.compte left join public.comptes c on c.id = v.compte
    where not a.tel_verifie order by v.cree_le desc;
end $$;

-- Valide un numéro : le message WhatsApp reçu vient bien de ce numéro et contient ce code.
create or replace function public.admin_verif_valider(p_tel text, p_code text)
returns boolean language plpgsql security definer set search_path = public as $$
declare c uuid;
begin
  if not public.is_admin() then raise exception 'admin'; end if;
  select v.compte into c from prive.verifs v join prive.acces a on a.compte = v.compte
    where a.tel = p_tel and upper(v.code) = upper(trim(p_code));
  if c is null then return false; end if;
  update prive.acces set tel_verifie = true, verifie_le = now() where compte = c;
  delete from prive.verifs where compte = c;
  return true;
end $$;

-- Retire la vérification d'un numéro (erreur ou boutique douteuse).
create or replace function public.admin_verif_retirer(p_tel text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin'; end if;
  update prive.acces set tel_verifie = false, verifie_le = null where tel = p_tel;
  return found;
end $$;

-- Code de déblocage pour un commerçant qui a perdu sa clé de secours et n'a pas d'empreinte.
-- À donner seulement après un message WhatsApp reçu depuis le numéro de la boutique.
create or replace function public.admin_deblocage(p_tel text)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare c uuid; k text := lpad(((('x'||encode(gen_random_bytes(4),'hex'))::bit(32)::bigint) % 100000000)::text, 8, '0');
begin
  if not public.is_admin() then raise exception 'admin'; end if;
  select compte into c from prive.acces where tel = p_tel;
  if c is null then return null; end if;
  insert into prive.deblocages(compte, code, par) values (c, crypt(k, gen_salt('bf', 8)), auth.uid())
    on conflict (compte) do update set code = excluded.code, par = excluded.par, expire_le = now() + interval '30 minutes';
  return k;
end $$;

-- Numéro WhatsApp qui reçoit les messages de vérification.
create or replace function public.admin_whatsapp(p_tel text)
returns text language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin'; end if;
  if p_tel is not null and p_tel !~ '^\d{8,15}$' then raise exception 'numero'; end if;
  if p_tel is not null then
    insert into prive.reglages values ('whatsapp_verif', p_tel) on conflict (cle) do update set valeur = excluded.valeur;
  end if;
  return (select valeur from prive.reglages where cle = 'whatsapp_verif');
end $$;

-- Numéros vérifiés (pour la liste des comptes de la page admin).
create or replace function public.admin_verifies()
returns table(tel text, verifie_le timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin'; end if;
  return query select a.tel, a.verifie_le from prive.acces a where a.tel_verifie;
end $$;

do $$ declare f text; begin
  foreach f in array array['admin_verifs()','admin_verif_valider(text,text)','admin_verif_retirer(text)',
    'admin_deblocage(text)','admin_whatsapp(text)','admin_verifies()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- ---------- 7. Comptes déjà créés : leur code actuel devient le code vérifié par le serveur ----------
-- (le mot de passe Supabase de ces comptes était déjà sha256('vigie|numéro|code') : on reprend sa forme chiffrée)
insert into prive.acces(compte, tel, verif)
select u.id, substring(u.email from '^t(\d{8,15})@comptes\.vigie\.app$'), u.encrypted_password
from auth.users u
where u.email ~ '^t\d{8,15}@comptes\.vigie\.app$' and u.encrypted_password like '$2%'
on conflict do nothing;
