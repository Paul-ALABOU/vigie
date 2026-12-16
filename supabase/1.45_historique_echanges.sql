-- =====================================================================
-- VIGIE back office 1.45 : historique des échanges par cliente (demande de Paul, 16 déc. 2026, 16 h 05 : « RAJOUTE LHISTORIQUE »)
--  * Chaque membre de l'équipe (agent, manager, chef d'agence) note un échange avec une boutique : message WhatsApp,
--    appel, visite ou simple note. Toute l'équipe voit l'historique de la boutique dans sa fiche.
--  * « Relancée ✓ » dans la rubrique Relances devient une note partagée : un collègue voit qui a relancé et quand,
--    et ne relance pas la même boutique une deuxième fois.
--  * On retire seulement sa propre note, dans les 24 heures ; le chef d'agence peut retirer n'importe laquelle.
--  * Aucune donnée existante n'est modifiée. Rien n'est envoyé aux boutiques : c'est un carnet interne.
--  * Chaque ajout et chaque retrait est noté dans le journal de l'équipe.
-- =====================================================================

create table if not exists prive.echanges (
  id bigint generated always as identity primary key,
  compte uuid not null references auth.users(id) on delete cascade,
  le timestamptz not null default now(),
  canal text not null check (canal in ('whatsapp', 'appel', 'visite', 'note')),
  texte text not null check (char_length(texte) between 1 and 500),
  relance text check (relance is null or char_length(relance) <= 120),
  par uuid,
  par_nom text,
  par_role text
);
create index if not exists echanges_compte on prive.echanges (compte, le desc);
create index if not exists echanges_relance on prive.echanges (le desc) where relance is not null;
alter table prive.echanges enable row level security;
revoke all on prive.echanges from public, anon, authenticated;

-- historique d'une boutique, le plus récent d'abord (toute l'équipe)
create or replace function public.admin_echanges(p_compte uuid)
returns table(id bigint, le timestamptz, canal text, texte text, relance text, par text, par_role text, retirable boolean)
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_exiger(1);
  return query select e.id, e.le, e.canal, e.texte, e.relance, e.par_nom, e.par_role,
         (public.admin_niveau() >= 3 or (e.par = auth.uid() and e.le > now() - interval '24 hours'))
    from prive.echanges e where e.compte = p_compte order by e.le desc limit 200;
end $$;

-- noter un échange (toute l'équipe) ; p_relance = la relance cochée dans la rubrique Relances, sinon null
create or replace function public.admin_echange_ajouter(p_compte uuid, p_canal text, p_texte text, p_relance text default null)
returns bigint
language plpgsql security definer set search_path = public as $$
declare s text; n bigint; t text;
begin
  perform public.admin_exiger(1);
  if p_canal is null or p_canal not in ('whatsapp', 'appel', 'visite', 'note') then
    raise exception 'canal' using errcode = '22023';
  end if;
  t := left(trim(regexp_replace(coalesce(p_texte, ''), '[[:cntrl:]<>]', ' ', 'g')), 500);
  if t = '' then raise exception 'texte' using errcode = '22023'; end if;
  select serie into s from prive.acces where compte = p_compte;
  if s is null then raise exception 'compte' using errcode = '22023'; end if;
  -- une même relance n'est notée qu'une fois tous les 60 jours
  if p_relance is not null and exists (select 1 from prive.echanges where relance = left(p_relance, 120) and le > now() - interval '60 days') then
    select e.id into n from prive.echanges e where e.relance = left(p_relance, 120) order by e.le desc limit 1;
    return n;
  end if;
  insert into prive.echanges(compte, canal, texte, relance, par, par_nom, par_role)
    select p_compte, p_canal, t, nullif(left(p_relance, 120), ''), auth.uid(), coalesce(m.nom, u.email::text), m.role
      from (select 1) x left join public.admins m on m.id = auth.uid() left join auth.users u on u.id = auth.uid()
    returning echanges.id into n;
  perform public.admin_noter(case when p_relance is null then 'echange_' || p_canal else 'relance' end, s);
  return n;
end $$;

-- retirer une note : la sienne dans les 24 heures, ou n'importe laquelle pour le chef d'agence
create or replace function public.admin_echange_retirer(p_id bigint)
returns boolean
language plpgsql security definer set search_path = public as $$
declare e prive.echanges; s text;
begin
  perform public.admin_exiger(1);
  select * into e from prive.echanges where id = p_id;
  if e.id is null then return false; end if;
  if public.admin_niveau() < 3 and not (e.par = auth.uid() and e.le > now() - interval '24 hours') then
    raise exception 'niveau' using errcode = '42501';
  end if;
  delete from prive.echanges where id = p_id;
  select serie into s from prive.acces where compte = e.compte;
  perform public.admin_noter('echange_retire', coalesce(s, '') || ' · ' || left(e.texte, 40));
  return true;
end $$;

-- relances déjà faites (60 derniers jours), partagées par toute l'équipe
create or replace function public.admin_relances_faites(p_jours int default 60)
returns table(id bigint, relance text, le timestamptz, par text, retirable boolean)
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_exiger(1);
  return query select distinct on (e.relance) e.id, e.relance, e.le, e.par_nom,
         (public.admin_niveau() >= 3 or (e.par = auth.uid() and e.le > now() - interval '24 hours'))
    from prive.echanges e
   where e.relance is not null and e.le > now() - make_interval(days => least(greatest(coalesce(p_jours, 60), 1), 90))
   order by e.relance, e.le desc;
end $$;

do $$ declare f text; begin
  foreach f in array array['admin_echanges(uuid)', 'admin_echange_ajouter(uuid,text,text,text)', 'admin_echange_retirer(bigint)', 'admin_relances_faites(integer)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
