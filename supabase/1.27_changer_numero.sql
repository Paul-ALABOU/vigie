-- =====================================================================
-- VIGIE 1.27 : changer le numéro de téléphone d'une boutique sans la perdre
-- À passer AVANT de déployer la fonction « compte » 1.27. Sans danger à relancer.
--
--  * Le commerçant change de numéro dans Mon compte. Il prouve que la boutique est à lui deux fois :
--    son code actuel ET sa clé de secours (ou son empreinte, ou un code de déblocage donné par VIGIE
--    au back office si la clé est perdue). La fonction « compte » vérifie tout ; ces fonctions ne sont
--    appelables que par elle (service_role).
--  * La boutique, ses données, ses appareils reconnus, ses empreintes et ses catalogues restent les mêmes ;
--    seuls le numéro de connexion et le numéro affiché sur les catalogues changent.
--  * Le nouveau numéro repart « non vérifié » : il faut refaire la vérification WhatsApp depuis ce numéro.
--  * L'ancien numéro est gardé 90 jours pour cette boutique : personne d'autre ne peut créer une boutique
--    avec, et un appareil qui se connecte encore avec l'ancien numéro ET le bon code apprend le nouveau
--    numéro (les erreurs comptent dans le même blocage que la connexion).
--  * Un changement tous les 7 jours au plus. Chaque changement est inscrit (back office : historique).
-- =====================================================================

alter table prive.acces add column if not exists tel_change_le timestamptz;

create table if not exists prive.tel_anciens(
  tel text primary key check (tel ~ '^\d{8,15}$'),
  compte uuid not null references auth.users(id) on delete cascade,
  verif text,                                   -- bcrypt du code lié à l'ancien numéro (jamais le code)
  change_le timestamptz not null default now(),
  jusqu timestamptz not null);
create index if not exists tel_anciens_compte on prive.tel_anciens(compte);

create table if not exists prive.tel_changements(
  id bigserial primary key,
  compte uuid not null references auth.users(id) on delete cascade,
  ancien text not null,
  nouveau text not null,
  moyen text not null check (moyen in ('secours', 'empreinte', 'deblocage')),
  le timestamptz not null default now());
create index if not exists tel_changements_compte on prive.tel_changements(compte, le desc);

-- Le nouveau numéro peut-il être pris par cette boutique ? 'ok', ou la raison du refus.
create or replace function public.vg_tel_libre(p_compte uuid, p_tel text)
returns text language plpgsql stable security definer set search_path = public as $$
declare a prive.acces%rowtype;
begin
  if p_tel is null or p_tel !~ '^225\d{10}$' then return 'donnees'; end if;
  select * into a from prive.acces where compte = p_compte;
  if not found then return 'compte'; end if;
  if a.tel = p_tel then return 'meme'; end if;
  if exists (select 1 from prive.acces where tel = p_tel) then return 'existe'; end if;
  if exists (select 1 from prive.tel_anciens where tel = p_tel and compte <> p_compte and jusqu > now()) then return 'existe'; end if;
  if a.tel_change_le > now() - interval '7 days' then return 'limite'; end if;
  return 'ok';
end $$;

-- Change le numéro (appelée par la fonction « compte » après les deux preuves et le changement de l'e-mail
-- de connexion). p_pw : empreinte sha256('vigie|nouveau numéro|code') calculée par l'appli. Renvoie l'ancien numéro.
create or replace function public.vg_tel_changer(p_compte uuid, p_nouveau text, p_pw text, p_moyen text)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare a prive.acces%rowtype; r text;
begin
  if p_pw is null or p_pw !~ '^[0-9a-f]{64}$' then raise exception 'pw'; end if;
  if p_moyen not in ('secours', 'empreinte', 'deblocage') then raise exception 'moyen'; end if;
  select * into a from prive.acces where compte = p_compte for update;      -- verrou : un seul changement à la fois
  if not found then raise exception 'compte'; end if;
  r := public.vg_tel_libre(p_compte, p_nouveau);
  if r <> 'ok' then raise exception '%', r; end if;
  insert into prive.tel_anciens(tel, compte, verif, jusqu) values (a.tel, p_compte, a.verif, now() + interval '90 days')
    on conflict (tel) do update set compte = excluded.compte, verif = excluded.verif, change_le = now(), jusqu = excluded.jusqu;
  delete from prive.tel_anciens where tel = p_nouveau;                       -- retour à un ancien numéro de cette boutique
  update prive.acces set tel = p_nouveau, verif = crypt(p_pw, gen_salt('bf', 10)), tel_verifie = false, verifie_le = null,
    tel_change_le = now(), echecs = 0, bloque_jusqu = null, maj_le = now() where compte = p_compte;
  delete from prive.verifs where compte = p_compte;                          -- l'ancien code WhatsApp ne vaut plus
  delete from prive.deblocages where compte = p_compte;                      -- un code de déblocage ne sert qu'une fois
  update public.catalogues set tel = p_nouveau, maj_le = now() where compte = p_compte;
  update public.comptes set tel = p_nouveau where id = p_compte;            -- le déclencheur reprend le numéro de l'e-mail
  insert into prive.tel_changements(compte, ancien, nouveau, moyen) values (p_compte, a.tel, p_nouveau, p_moyen);
  return a.tel;
end $$;

-- Ancien numéro + bon code (appareil resté sur l'ancien numéro) : renvoie le nouveau numéro.
-- Mauvais code : compte comme une erreur de connexion de la boutique (même blocage).
create or replace function public.vg_tel_ancien(p_tel text, p_pw text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare o prive.tel_anciens%rowtype; a prive.acces%rowtype;
begin
  select * into o from prive.tel_anciens where tel = p_tel and jusqu > now();
  if not found or exists (select 1 from prive.acces where tel = p_tel) then return json_build_object('err', 'inconnu'); end if;
  select * into a from prive.acces where compte = o.compte for update;
  if not found then return json_build_object('err', 'inconnu'); end if;
  if a.bloque_jusqu > now() then
    return json_build_object('err', 'bloque', 'reste', ceil(extract(epoch from a.bloque_jusqu - now())));
  end if;
  if o.verif is not null and p_pw ~ '^[0-9a-f]{64}$' and crypt(p_pw, o.verif) = o.verif then
    return json_build_object('nouveau', a.tel);
  end if;
  perform pg_sleep(0.2);
  return prive.echec(a.compte);
end $$;

-- Création d'une boutique : un numéro gardé pour une autre boutique (changement récent) est refusé.
create or replace function public.vg_tel_reserve(p_tel text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from prive.tel_anciens where tel = p_tel and jusqu > now())
$$;

-- Changement du code : l'ancien code ne doit plus permettre de retrouver le nouveau numéro.
create or replace function public.vg_acces_changer(p_compte uuid, p_pw text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_pw !~ '^[0-9a-f]{64}$' then raise exception 'pw'; end if;
  update prive.acces set verif = crypt(p_pw, gen_salt('bf', 10)), echecs = 0, bloque_jusqu = null, maj_le = now() where compte = p_compte;
  update prive.tel_anciens set verif = null where compte = p_compte;
end $$;

do $$ declare f text; begin
  foreach f in array array['vg_tel_libre(uuid,text)', 'vg_tel_changer(uuid,text,text,text)', 'vg_tel_ancien(text,text)',
    'vg_tel_reserve(text)', 'vg_acces_changer(uuid,text)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
    execute format('grant execute on function public.%s to service_role', f);
  end loop;
end $$;

-- Back office : historique des changements de numéro (tous les niveaux le lisent).
create or replace function public.admin_tel_changements(p_q text default '')
returns table(client text, boutique text, ancien text, nouveau text, moyen text, le timestamptz, verifie boolean)
language plpgsql stable security definer set search_path = public as $$
declare q text := lower(trim(coalesce(p_q, '')));
begin
  perform public.admin_exiger(1);
  return query select a.serie, co.boutique, t.ancien, t.nouveau, t.moyen, t.le, a.tel_verifie
    from prive.tel_changements t join prive.acces a on a.compte = t.compte left join public.comptes co on co.id = t.compte
    where q = '' or t.ancien like '%' || q || '%' or t.nouveau like '%' || q || '%'
       or lower(coalesce(co.boutique, '')) like '%' || q || '%' or lower(coalesce(a.serie, '')) like '%' || q || '%'
    order by t.le desc limit 200;
end $$;
revoke all on function public.admin_tel_changements(text) from public, anon;
grant execute on function public.admin_tel_changements(text) to authenticated;
