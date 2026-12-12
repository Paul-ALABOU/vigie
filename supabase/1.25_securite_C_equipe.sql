-- =====================================================================
-- VIGIE 1.25 — partie C : équipe du back office en trois niveaux
-- À exécuter juste après la partie A (1.25_securite.sql), dans SQL Editor.
--
--   Agent          : valide l'ouverture des boutiques (numéro), passe une commande pour un client,
--                    assiste un client ; voit le tableau de bord, les comptes et ses propres actions
--   Manager        : + gère les agents (ajout, retrait), voit leurs actions et leurs heures,
--                    code de déblocage, retrait d'une vérification, export des comptes
--   Chef d'agence  : + gère les managers et les agents, voit leurs actions et leurs heures,
--                    numéro WhatsApp de vérification
--
-- Les droits sont vérifiés par le serveur dans chaque fonction : masquer un bouton
-- ne suffit pas, une demande directe au serveur est refusée de la même façon.
-- Les administrateurs déjà présents deviennent « Chef d'agence ».
-- =====================================================================

alter table public.admins add column if not exists role text not null default 'chef';
alter table public.admins add column if not exists nom text;
alter table public.admins add column if not exists ajoute_le timestamptz not null default now();
alter table public.admins add column if not exists ajoute_par uuid;
alter table public.admins drop constraint if exists admins_role_ok;
alter table public.admins add constraint admins_role_ok check (role in ('agent', 'manager', 'chef'));
-- Personne ne change son propre niveau en écrivant dans la table : seules les fonctions ci-dessous le peuvent.
revoke insert, update, delete on public.admins from anon, authenticated;

-- Journal des actions sensibles (qui, quoi, sur quel numéro, quand)
create table if not exists prive.journal (
  id bigint generated always as identity primary key,
  quand timestamptz not null default now(),
  par uuid,
  action text not null,
  cible text
);
create index if not exists journal_quand on prive.journal (quand desc);
revoke all on prive.journal from public, anon, authenticated;

-- Niveau du compte connecté : 0 (pas admin), 1 agent, 2 manager, 3 chef d'agence
create or replace function public.admin_niveau()
returns int language sql stable security definer set search_path = public as $$
  select coalesce((select case role when 'chef' then 3 when 'manager' then 2 when 'agent' then 1 end
                   from public.admins where id = auth.uid()), 0)
$$;

create or replace function public.admin_role()
returns text language sql stable security definer set search_path = public as $$
  select role from public.admins where id = auth.uid()
$$;

create or replace function public.admin_exiger(p_min int)
returns void language plpgsql stable security definer set search_path = public as $$
begin
  if public.admin_niveau() < p_min then raise exception 'niveau' using errcode = '42501'; end if;
end $$;

create or replace function public.admin_noter(p_action text, p_cible text)
returns void language sql security definer set search_path = public as $$
  insert into prive.journal(par, action, cible) values (auth.uid(), p_action, left(p_cible, 80))
$$;

-- ---------- Fonctions de la page admin, avec leur niveau ----------
create or replace function public.admin_verif_valider(p_tel text, p_code text)
returns boolean language plpgsql security definer set search_path = public as $$
declare c uuid;
begin
  perform public.admin_exiger(1);
  select v.compte into c from prive.verifs v join prive.acces a on a.compte = v.compte
    where a.tel = p_tel and upper(v.code) = upper(trim(p_code));
  if c is null then return false; end if;
  update prive.acces set tel_verifie = true, verifie_le = now() where compte = c;
  delete from prive.verifs where compte = c;
  perform public.admin_noter('numero_valide', p_tel);
  return true;
end $$;

create or replace function public.admin_verif_retirer(p_tel text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_exiger(2);
  update prive.acces set tel_verifie = false, verifie_le = null where tel = p_tel;
  if found then perform public.admin_noter('verification_retiree', p_tel); end if;
  return found;
end $$;

create or replace function public.admin_deblocage(p_tel text)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare c uuid; k text := lpad(((('x'||encode(gen_random_bytes(4),'hex'))::bit(32)::bigint) % 100000000)::text, 8, '0');
begin
  perform public.admin_exiger(2);
  select compte into c from prive.acces where tel = p_tel;
  if c is null then return null; end if;
  insert into prive.deblocages(compte, code, par) values (c, crypt(k, gen_salt('bf', 8)), auth.uid())
    on conflict (compte) do update set code = excluded.code, par = excluded.par, expire_le = now() + interval '30 minutes';
  perform public.admin_noter('code_deblocage', p_tel);
  return k;
end $$;

-- Lecture du numéro WhatsApp : tous les niveaux ; changement : chef d'agence seulement.
create or replace function public.admin_whatsapp(p_tel text)
returns text language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_exiger(case when p_tel is null then 1 else 3 end);
  if p_tel is not null and p_tel !~ '^\d{8,15}$' then raise exception 'numero'; end if;
  if p_tel is not null then
    insert into prive.reglages values ('whatsapp_verif', p_tel) on conflict (cle) do update set valeur = excluded.valeur;
    perform public.admin_noter('numero_whatsapp', p_tel);
  end if;
  return (select valeur from prive.reglages where cle = 'whatsapp_verif');
end $$;

-- Export des comptes : la page demande l'accord du serveur (manager et plus) et l'export est noté.
create or replace function public.admin_export()
returns boolean language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_exiger(2);
  perform public.admin_noter('export_comptes', null);
  return true;
end $$;

-- ---------- Hiérarchie ----------
-- Règle unique, vérifiée par le serveur : on n'agit que sur un membre de niveau
-- strictement inférieur au sien, et on ne donne qu'un niveau strictement inférieur au sien.
--   Chef d'agence : gère les managers et les agents (donne « agent » ou « manager »)
--   Manager       : gère les agents seulement (donne « agent »)
--   Agent         : ne gère personne
-- Personne n'agit sur soi-même. Un chef d'agence ne s'ajoute que par SQL (voir la fin du fichier).
create or replace function public.vg_admin_niveau(p_uid uuid)
returns int language sql stable security definer set search_path = public as $$
  select coalesce((select case role when 'chef' then 3 when 'manager' then 2 when 'agent' then 1 end
                   from public.admins where id = p_uid), 0)
$$;

create or replace function public.vg_niveau_role(p_role text)
returns int language sql immutable as $$
  select case p_role when 'chef' then 3 when 'manager' then 2 when 'agent' then 1 else 0 end
$$;

-- Peut-on gérer ce membre ? (niveau du membre < niveau de l'appelant, et pas soi-même)
create or replace function public.vg_peut_gerer(p_par uuid, p_cible uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select p_par is distinct from p_cible and public.vg_admin_niveau(p_par) >= 2
     and public.vg_admin_niveau(p_cible) < public.vg_admin_niveau(p_par)
$$;

-- Le journal garde le niveau et le nom de l'auteur au moment de l'action,
-- pour que le filtrage par niveau tienne même après un départ ou un changement de niveau.
alter table prive.journal add column if not exists par_role text;
alter table prive.journal add column if not exists par_nom text;

create or replace function public.admin_noter(p_action text, p_cible text)
returns void language sql security definer set search_path = public as $$
  insert into prive.journal(par, par_role, par_nom, action, cible)
  select auth.uid(), a.role, coalesce(a.nom, u.email::text), p_action, left(p_cible, 80)
    from (select 1) x left join public.admins a on a.id = auth.uid() left join auth.users u on u.id = auth.uid()
$$;

-- Le journal ne se modifie ni ne s'efface, même par le chef d'agence (seul le propriétaire de la base le peut).
create or replace function prive.journal_fige() returns trigger language plpgsql as $$
begin raise exception 'journal en lecture seule'; end $$;
drop trigger if exists journal_fige on prive.journal;
create trigger journal_fige before update or delete on prive.journal
  for each row execute function prive.journal_fige();

-- ---------- Équipe ----------
-- Chef d'agence : voit toute l'équipe ; Manager : se voit lui-même et les agents.
-- « gerable » dit si l'appelant peut changer le niveau du membre ou le retirer.
drop function if exists public.admin_equipe();
create or replace function public.admin_equipe()
returns table(id uuid, email text, nom text, role text, ajoute_le timestamptz, vu_le timestamptz, gerable boolean)
language plpgsql stable security definer set search_path = public as $$
declare n int := public.admin_niveau();
begin
  perform public.admin_exiger(2);
  return query select a.id, u.email::text, a.nom, a.role, a.ajoute_le, u.last_sign_in_at,
      public.vg_peut_gerer(auth.uid(), a.id)
    from public.admins a left join auth.users u on u.id = a.id
    where a.id = auth.uid() or n = 3 or public.vg_niveau_role(a.role) < n
    order by a.ajoute_le;
end $$;

create or replace function public.admin_equipe_role(p_id uuid, p_role text)
returns boolean language plpgsql security definer set search_path = public as $$
declare n int;
begin
  perform public.admin_exiger(2);
  n := public.admin_niveau();
  if p_role not in ('agent', 'manager', 'chef') then raise exception 'role'; end if;
  if p_id = auth.uid() then raise exception 'soi'; end if;
  if not public.vg_peut_gerer(auth.uid(), p_id) then raise exception 'niveau' using errcode = '42501'; end if;
  if public.vg_niveau_role(p_role) >= n then raise exception 'niveau' using errcode = '42501'; end if;
  update public.admins set role = p_role where id = p_id;
  if found then perform public.admin_noter('niveau_' || p_role, (select email from auth.users where id = p_id)); end if;
  return found;
end $$;

create or replace function public.admin_equipe_retirer(p_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare m text := (select email from auth.users where id = p_id);
begin
  perform public.admin_exiger(2);
  if p_id = auth.uid() then raise exception 'soi'; end if;
  if not public.vg_peut_gerer(auth.uid(), p_id) then raise exception 'niveau' using errcode = '42501'; end if;
  delete from public.admins where id = p_id;
  if found then
    update prive.sessions set fin = least(fin, now()) where membre = p_id and fin > now();
    perform public.admin_noter('membre_retire', m);
  end if;
  return found;
end $$;

-- Journal visible selon le niveau (niveau de l'auteur au moment de l'action) :
--   Chef d'agence : ses actions, celles des managers et des agents
--   Manager       : ses actions et celles des agents
--   Agent         : ses propres actions
drop function if exists public.admin_journal();
create or replace function public.admin_journal(p_membre uuid default null, p_jour date default null)
returns table(quand timestamptz, par_id uuid, par text, par_role text, action text, cible text)
language plpgsql stable security definer set search_path = public as $$
declare n int := public.admin_niveau();
begin
  perform public.admin_exiger(1);
  return query select j.quand, j.par, coalesce(a.nom, j.par_nom, u.email::text, '?'), j.par_role, j.action, j.cible
    from prive.journal j left join public.admins a on a.id = j.par left join auth.users u on u.id = j.par
    where (j.par = auth.uid() or public.vg_niveau_role(coalesce(j.par_role, 'chef')) < n)
      and (p_membre is null or j.par = p_membre)
      and (p_jour is null or j.quand >= p_jour and j.quand < p_jour + 1)
    order by j.quand desc limit 300;
end $$;

-- ---------- Heures de travail ----------
-- La page admin « pointe » toutes les 5 minutes tant qu'elle est ouverte et visible.
-- Une plage reste ouverte tant que les pointages se suivent à moins de 12 minutes.
create table if not exists prive.sessions (
  id bigint generated always as identity primary key,
  membre uuid not null,
  debut timestamptz not null default now(),
  fin timestamptz not null default now()
);
create index if not exists sessions_membre on prive.sessions (membre, fin desc);
revoke all on prive.sessions from public, anon, authenticated;

create or replace function public.admin_pointage()
returns void language plpgsql security definer set search_path = public as $$
declare s bigint;
begin
  perform public.admin_exiger(1);
  select id into s from prive.sessions where membre = auth.uid() and fin > now() - interval '12 minutes'
    order by fin desc limit 1;
  if s is not null then
    update prive.sessions set fin = now() where id = s;
  else
    insert into prive.sessions(membre) values (auth.uid());
    perform public.admin_noter('connexion', null);
  end if;
end $$;

-- Heures d'une journée pour chaque membre visible (même règle que l'équipe).
create or replace function public.admin_heures(p_jour date default current_date)
returns table(id uuid, nom text, role text, arrivee timestamptz, depart timestamptz,
              minutes int, actions int, derniere_action timestamptz)
language plpgsql stable security definer set search_path = public as $$
declare n int := public.admin_niveau(); d0 timestamptz := p_jour::timestamptz; d1 timestamptz := (p_jour + 1)::timestamptz;
begin
  perform public.admin_exiger(2);
  return query
  select a.id, coalesce(a.nom, u.email::text), a.role,
    (select min(greatest(s.debut, d0)) from prive.sessions s where s.membre = a.id and s.fin > d0 and s.debut < d1),
    (select max(least(s.fin, d1)) from prive.sessions s where s.membre = a.id and s.fin > d0 and s.debut < d1),
    coalesce((select (sum(extract(epoch from least(s.fin, d1) - greatest(s.debut, d0))) / 60)::int
              from prive.sessions s where s.membre = a.id and s.fin > d0 and s.debut < d1), 0),
    (select count(*)::int from prive.journal j where j.par = a.id and j.quand >= d0 and j.quand < d1 and j.action <> 'connexion'),
    (select max(j.quand) from prive.journal j where j.par = a.id and j.quand >= d0 and j.quand < d1 and j.action <> 'connexion')
  from public.admins a left join auth.users u on u.id = a.id
  where a.id = auth.uid() or public.vg_niveau_role(a.role) < n
  order by a.ajoute_le;
end $$;

-- ---------- Missions de l'agent ----------
-- 1) Valider l'ouverture d'une boutique : c'est admin_verif_valider (niveau 1, plus haut).
-- 2) Commande pour un client : l'agent choisit une boutique, saisit le client,
--    reçoit une référence ; le livre numérique de la boutique s'ouvre avec la référence
--    écrite dans le message WhatsApp envoyé à la boutique.
create table if not exists prive.commandes_assistees (
  ref text primary key,
  quand timestamptz not null default now(),
  par uuid not null,
  catalogue text not null,
  boutique text,
  client text not null,
  client_tel text
);
revoke all on prive.commandes_assistees from public, anon, authenticated;

create or replace function public.admin_boutiques(p_q text default '')
returns table(id text, boutique text, tel text, verifie boolean)
language plpgsql stable security definer set search_path = public as $$
declare q text := lower(trim(coalesce(p_q, '')));
begin
  perform public.admin_exiger(1);
  return query select c.id, c.boutique, c.tel, coalesce(a.tel_verifie, false)
    from public.catalogues c left join prive.acces a on a.compte = c.compte
    where not c.bloque and (q = '' or lower(c.boutique) like '%' || q || '%' or c.tel like '%' || q || '%')
    order by coalesce(a.tel_verifie, false) desc, c.boutique limit 30;
end $$;

create or replace function public.admin_commande(p_catalogue text, p_client text, p_tel text)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare b text; r text;
begin
  perform public.admin_exiger(1);
  p_client := left(regexp_replace(trim(coalesce(p_client, '')), '[\r\n<>]', ' ', 'g'), 60);
  p_tel := nullif(regexp_replace(coalesce(p_tel, ''), '\D', '', 'g'), '');
  if p_client = '' then raise exception 'client'; end if;
  if p_tel is not null and p_tel !~ '^\d{8,15}$' then raise exception 'numero'; end if;
  select boutique into b from public.catalogues where id = p_catalogue and not bloque;
  if not found then raise exception 'boutique'; end if;
  if (select count(*) from prive.commandes_assistees where par = auth.uid() and quand > now() - interval '1 day') >= 100 then
    raise exception 'limite';
  end if;
  r := 'VIGIE-C-' || upper(encode(gen_random_bytes(4), 'hex'));
  insert into prive.commandes_assistees(ref, par, catalogue, boutique, client, client_tel)
    values (r, auth.uid(), p_catalogue, b, p_client, p_tel);
  perform public.admin_noter('commande_client', r || ' · ' || coalesce(b, p_catalogue));
  return r;
end $$;

-- Vérifier une référence (pour un chef ou un manager, ou pour répondre à une boutique).
create or replace function public.admin_commande_verifier(p_ref text)
returns table(ref text, quand timestamptz, par text, boutique text, client text, client_tel text)
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_exiger(1);
  return query select c.ref, c.quand, coalesce(a.nom, u.email::text), c.boutique, c.client, c.client_tel
    from prive.commandes_assistees c left join public.admins a on a.id = c.par left join auth.users u on u.id = c.par
    where c.ref = upper(trim(p_ref));
end $$;

-- 3) Assister un client : fiche d'assistance (boutique, client, objet, note).
create table if not exists prive.assistances (
  id bigint generated always as identity primary key,
  quand timestamptz not null default now(),
  par uuid not null,
  par_role text,
  boutique text,
  client text not null,
  objet text not null,
  note text
);
revoke all on prive.assistances from public, anon, authenticated;

create or replace function public.admin_assistance(p_boutique text, p_client text, p_objet text, p_note text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_exiger(1);
  if coalesce(trim(p_client), '') = '' or coalesce(trim(p_objet), '') = '' then raise exception 'client'; end if;
  if (select count(*) from prive.assistances where par = auth.uid() and quand > now() - interval '1 day') >= 200 then
    raise exception 'limite';
  end if;
  insert into prive.assistances(par, par_role, boutique, client, objet, note)
    values (auth.uid(), public.admin_role(), left(trim(p_boutique), 80), left(trim(p_client), 60),
            left(trim(p_objet), 80), left(trim(p_note), 500));
  perform public.admin_noter('assistance', left(trim(p_objet), 40) || ' · ' || left(trim(p_client), 30));
  return true;
end $$;

-- Agent : ses fiches ; Manager : les siennes et celles des agents ; Chef : toutes sauf celles des autres chefs.
create or replace function public.admin_assistances()
returns table(quand timestamptz, par text, boutique text, client text, objet text, note text)
language plpgsql stable security definer set search_path = public as $$
declare n int := public.admin_niveau();
begin
  perform public.admin_exiger(1);
  return query select s.quand, coalesce(a.nom, u.email::text, '?'), s.boutique, s.client, s.objet, s.note
    from prive.assistances s left join public.admins a on a.id = s.par left join auth.users u on u.id = s.par
    where s.par = auth.uid() or public.vg_niveau_role(coalesce(s.par_role, 'chef')) < n
    order by s.quand desc limit 200;
end $$;

-- ---------- Ajout d'un membre (appelé par la fonction serveur « compte ») ----------
create or replace function public.vg_uid_email(p_email text)
returns uuid language sql stable security definer set search_path = public as $$
  select id from auth.users where lower(email) = lower(trim(p_email)) limit 1
$$;

-- Vérifie l'ajout avant de créer quoi que ce soit : renvoie un code d'erreur ou null.
create or replace function public.vg_equipe_peut(p_par uuid, p_email text, p_role text)
returns text language plpgsql stable security definer set search_path = public as $$
declare n int := public.vg_admin_niveau(p_par); c uuid := public.vg_uid_email(p_email);
begin
  if n < 2 then return 'niveau'; end if;
  if p_role not in ('agent', 'manager', 'chef') then return 'role'; end if;
  if public.vg_niveau_role(p_role) >= n then return 'niveau'; end if;
  if c = p_par then return 'soi'; end if;
  if c is not null and exists (select 1 from public.admins where id = c) and not public.vg_peut_gerer(p_par, c) then
    return 'niveau';
  end if;
  if (select count(*) from prive.journal where par = p_par and action like 'membre_ajoute_%'
        and quand > now() - interval '1 day') >= 20 then return 'limite'; end if;
  return null;
end $$;

create or replace function public.vg_equipe_ajouter(p_par uuid, p_uid uuid, p_role text, p_nom text)
returns boolean language plpgsql security definer set search_path = public as $$
declare e text := public.vg_equipe_peut(p_par, (select email from auth.users where id = p_uid), p_role);
begin
  if e is not null then raise exception '%', e; end if;
  if p_uid = p_par then raise exception 'soi'; end if;
  insert into public.admins(id, role, nom, ajoute_par) values (p_uid, p_role, nullif(left(trim(p_nom), 60), ''), p_par)
    on conflict (id) do update set role = excluded.role, nom = coalesce(excluded.nom, public.admins.nom);
  insert into prive.journal(par, par_role, par_nom, action, cible)
    select p_par, a.role, coalesce(a.nom, u.email::text), 'membre_ajoute_' || p_role,
           (select left(email, 80) from auth.users where id = p_uid)
    from public.admins a left join auth.users u on u.id = a.id where a.id = p_par;
  return true;
end $$;

do $$ declare f text; begin
  foreach f in array array['admin_niveau()','admin_role()','admin_verif_valider(text,text)','admin_verif_retirer(text)',
    'admin_deblocage(text)','admin_whatsapp(text)','admin_export()','admin_equipe()','admin_equipe_role(uuid,text)',
    'admin_equipe_retirer(uuid)','admin_journal(uuid,date)','admin_pointage()','admin_heures(date)',
    'admin_boutiques(text)','admin_commande(text,text,text)','admin_commande_verifier(text)',
    'admin_assistance(text,text,text,text)','admin_assistances()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
  foreach f in array array['admin_exiger(int)','admin_noter(text,text)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
  end loop;
  foreach f in array array['vg_admin_niveau(uuid)','vg_uid_email(text)','vg_equipe_ajouter(uuid,uuid,text,text)',
    'vg_equipe_peut(uuid,text,text)','vg_peut_gerer(uuid,uuid)','vg_niveau_role(text)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
    execute format('grant execute on function public.%s to service_role', f);
  end loop;
end $$;

-- ---------- Ajouter un autre chef d'agence (par SQL seulement) ----------
-- Personne ne peut nommer un chef d'agence depuis la page. Pour en ajouter un :
--   1. il se connecte une fois à la page admin avec son e-mail (il n'y verra rien) ;
--   2. puis, ici :  insert into public.admins(id, role, nom)
--        select id, 'chef', 'Prénom' from auth.users where email = 'son@email'
--        on conflict (id) do update set role = 'chef';
