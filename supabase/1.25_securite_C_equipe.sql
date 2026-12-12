-- =====================================================================
-- VIGIE 1.25 — partie C : équipe du back office en trois niveaux
-- À exécuter juste après la partie A (1.25_securite.sql), dans SQL Editor.
--
--   Agent          : tableau de bord, appareils, comptes (lecture), validation des numéros
--   Manager        : + code de déblocage, retrait d'une vérification, export des comptes
--   Chef d'agence  : + numéro WhatsApp de vérification, équipe (ajout, niveau, retrait), journal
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

-- ---------- Équipe (chef d'agence) ----------
create or replace function public.admin_equipe()
returns table(id uuid, email text, nom text, role text, ajoute_le timestamptz, vu_le timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_exiger(3);
  return query select a.id, u.email::text, a.nom, a.role, a.ajoute_le, u.last_sign_in_at
    from public.admins a left join auth.users u on u.id = a.id order by a.ajoute_le;
end $$;

create or replace function public.admin_equipe_role(p_id uuid, p_role text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_exiger(3);
  if p_role not in ('agent', 'manager', 'chef') then raise exception 'role'; end if;
  if p_id = auth.uid() then raise exception 'soi'; end if;
  update public.admins set role = p_role where id = p_id;
  if found then perform public.admin_noter('niveau_' || p_role, (select email from auth.users where id = p_id)); end if;
  return found;
end $$;

create or replace function public.admin_equipe_retirer(p_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare m text := (select email from auth.users where id = p_id);
begin
  perform public.admin_exiger(3);
  if p_id = auth.uid() then raise exception 'soi'; end if;
  delete from public.admins where id = p_id;
  if found then perform public.admin_noter('membre_retire', m); end if;
  return found;
end $$;

create or replace function public.admin_journal()
returns table(quand timestamptz, par text, action text, cible text)
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_exiger(3);
  return query select j.quand, coalesce(a.nom, u.email::text, '?'), j.action, j.cible
    from prive.journal j left join public.admins a on a.id = j.par left join auth.users u on u.id = j.par
    order by j.quand desc limit 200;
end $$;

-- Appelées par la fonction serveur « compte » (clé secrète) pour ajouter un membre par e-mail.
create or replace function public.vg_admin_niveau(p_uid uuid)
returns int language sql stable security definer set search_path = public as $$
  select coalesce((select case role when 'chef' then 3 when 'manager' then 2 when 'agent' then 1 end
                   from public.admins where id = p_uid), 0)
$$;

create or replace function public.vg_uid_email(p_email text)
returns uuid language sql stable security definer set search_path = public as $$
  select id from auth.users where lower(email) = lower(trim(p_email)) limit 1
$$;

create or replace function public.vg_equipe_ajouter(p_par uuid, p_uid uuid, p_role text, p_nom text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if public.vg_admin_niveau(p_par) < 3 then raise exception 'niveau'; end if;
  if p_role not in ('agent', 'manager', 'chef') then raise exception 'role'; end if;
  if p_uid = p_par then raise exception 'soi'; end if;
  insert into public.admins(id, role, nom, ajoute_par) values (p_uid, p_role, nullif(left(trim(p_nom), 60), ''), p_par)
    on conflict (id) do update set role = excluded.role, nom = coalesce(excluded.nom, public.admins.nom);
  insert into prive.journal(par, action, cible)
    values (p_par, 'membre_ajoute_' || p_role, (select left(email, 80) from auth.users where id = p_uid));
  return true;
end $$;

do $$ declare f text; begin
  foreach f in array array['admin_niveau()','admin_role()','admin_verif_valider(text,text)','admin_verif_retirer(text)',
    'admin_deblocage(text)','admin_whatsapp(text)','admin_export()','admin_equipe()','admin_equipe_role(uuid,text)',
    'admin_equipe_retirer(uuid)','admin_journal()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
  foreach f in array array['admin_exiger(int)','admin_noter(text,text)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
  end loop;
  foreach f in array array['vg_admin_niveau(uuid)','vg_uid_email(text)','vg_equipe_ajouter(uuid,uuid,text,text)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
    execute format('grant execute on function public.%s to service_role', f);
  end loop;
end $$;
