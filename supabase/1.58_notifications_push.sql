-- VIGIE : notifications « push » (Paul, 22 déc. : faire revenir les vendeuses qui ont déjà installé l'appli)
-- Gratuit : les notifications passent par le service du navigateur du téléphone (Google pour Android/Chrome,
-- Apple pour iPhone, Mozilla pour Firefox). Aucun SMS, aucun frais.
-- 1. Chaque appareil qui accepte les notifications enregistre son « adresse push » (avec ou sans boutique créée).
-- 2. Le chef d'agence envoie une annonce existante en notification, depuis le back office, à un groupe choisi.
-- 3. La fonction serveur « notif » chiffre et envoie ; une adresse morte (appli désinstallée, refus) est effacée.

create table if not exists prive.push_abos (
  endpoint  text primary key,
  p256dh    text not null,
  auth      text not null,
  install   uuid,
  compte    uuid,
  plateforme text,
  version   text,
  cree_le   timestamptz not null default now(),
  vu_le     timestamptz not null default now()
);
create index if not exists push_abos_install on prive.push_abos(install);
create index if not exists push_abos_compte on prive.push_abos(compte);

create table if not exists prive.push_envois (
  id        bigserial primary key,
  annonce   bigint not null references prive.annonces(id),
  cible     text not null,
  jours     int,
  par       uuid,
  par_nom   text,
  le        timestamptz not null default now(),
  vises     int not null default 0,
  ok        int not null default 0,
  echecs    int not null default 0,
  fini_le   timestamptz
);
create table if not exists prive.push_recus (
  envoi     bigint not null references prive.push_envois(id) on delete cascade,
  endpoint  text not null,
  etat      text not null default 'envoi',   -- envoi | ok | echec
  ouvert_le timestamptz,
  primary key (envoi, endpoint)
);
create index if not exists push_recus_ep on prive.push_recus(endpoint);

-- adresse push valable : https, chez un service de notifications connu (évite qu'on fasse appeler n'importe quelle adresse au serveur)
create or replace function prive.push_ep_ok(p text) returns boolean language sql immutable as $$
  select p ~ '^https://([a-z0-9-]+\.)*(fcm\.googleapis\.com|android\.googleapis\.com|push\.services\.mozilla\.com|push\.apple\.com|notify\.windows\.com)/[A-Za-z0-9_\-:./%=+~]+$'
     and char_length(p) between 40 and 1000
$$;

-- l'appareil (avec ou sans boutique) enregistre ou rafraîchit son adresse push
create or replace function public.vigie_push_abo(p_install uuid, p_endpoint text, p_p256dh text, p_auth text, p_plat text default null, p_ver text default null)
returns json language plpgsql security definer set search_path to 'public' as $$
declare me uuid := auth.uid(); k uuid;
begin
  if p_install is null or not prive.push_ep_ok(p_endpoint) then raise exception 'adresse'; end if;
  if p_p256dh !~ '^[A-Za-z0-9_-]{80,100}$' or p_auth !~ '^[A-Za-z0-9_-]{16,32}$' then raise exception 'cles'; end if;
  if me is not null and exists (select 1 from public.comptes c where c.id = me) then k := me; end if;
  if (select count(*) from prive.push_abos) >= 20000 and not exists (select 1 from prive.push_abos where endpoint = p_endpoint) then raise exception 'plein'; end if;
  insert into prive.push_abos (endpoint, p256dh, auth, install, compte, plateforme, version)
    values (p_endpoint, p_p256dh, p_auth, p_install, k, left(p_plat, 20), left(p_ver, 12))
  on conflict (endpoint) do update set p256dh = excluded.p256dh, auth = excluded.auth, install = excluded.install,
    compte = coalesce(excluded.compte, prive.push_abos.compte), plateforme = excluded.plateforme, version = excluded.version, vu_le = now();
  -- un appareil garde au plus 2 adresses (les plus récentes)
  delete from prive.push_abos a where a.install = p_install and a.endpoint not in
    (select b.endpoint from prive.push_abos b where b.install = p_install order by b.vu_le desc limit 2);
  return json_build_object('ok', true, 'compte', k is not null);
end $$;

-- l'appareil retire son adresse (notifications désactivées dans VIGIE)
create or replace function public.vigie_push_retirer(p_endpoint text) returns void
language sql security definer set search_path to 'public' as $$
  delete from prive.push_abos where endpoint = p_endpoint
$$;

-- appui sur la notification : compté « ouverte »
create or replace function public.vigie_push_ouvert(p_envoi bigint, p_endpoint text) returns void
language sql security definer set search_path to 'public' as $$
  update prive.push_recus set ouvert_le = coalesce(ouvert_le, now()) where envoi = p_envoi and endpoint = p_endpoint
$$;

-- qui reçoit, groupe par groupe
--  tous : tous les appareils abonnés ; testeurs : comptes Testeur ; sans_boutique : appareils sans boutique créée ;
--  inactives : appareils où VIGIE n'a pas été ouverte depuis p_jours jours. Les boutiques « Inactif » au back office ne reçoivent rien.
create or replace function prive.push_groupe(p_cible text, p_jours int)
returns setof prive.push_abos language sql stable security definer set search_path to 'public' as $$
  select a.* from prive.push_abos a
    left join public.installs i on i.id = a.install
    where coalesce((select s.statut from prive.statuts s where s.compte = coalesce(a.compte, i.compte)), 'actif') <> 'inactif'
      and case p_cible
        when 'tous' then true
        when 'testeurs' then exists (select 1 from prive.statuts s where s.compte = coalesce(a.compte, i.compte) and s.statut = 'testeur')
        when 'sans_boutique' then a.compte is null and i.compte is null
        when 'inactives' then greatest(coalesce(i.dernier, a.vu_le), a.vu_le) < now() - make_interval(days => greatest(coalesce(p_jours, 7), 1))
        else false end
$$;

-- back office : nombre d'appareils abonnés par groupe (toute l'équipe)
create or replace function public.admin_push_compter() returns json
language plpgsql stable security definer set search_path to 'public' as $$
begin
  perform public.admin_exiger(1);
  return json_build_object(
    'tous', (select count(*) from prive.push_groupe('tous', null)),
    'testeurs', (select count(*) from prive.push_groupe('testeurs', null)),
    'sans_boutique', (select count(*) from prive.push_groupe('sans_boutique', null)),
    'inactives_3', (select count(*) from prive.push_groupe('inactives', 3)),
    'inactives_7', (select count(*) from prive.push_groupe('inactives', 7)),
    'inactives_14', (select count(*) from prive.push_groupe('inactives', 14)),
    'inactives_30', (select count(*) from prive.push_groupe('inactives', 30)),
    'appareils', (select count(*) from public.installs),
    'android', (select count(*) from prive.push_abos where plateforme = 'android'),
    'iphone', (select count(*) from prive.push_abos where plateforme = 'iphone'),
    'ordinateur', (select count(*) from prive.push_abos where plateforme not in ('android', 'iphone')));
end $$;

-- back office : les envois en notification de chaque annonce
create or replace function public.admin_push_envois() returns table(id bigint, annonce bigint, cible text, jours int, par text, le timestamptz, vises int, ok int, echecs int, ouverts int, fini boolean)
language plpgsql stable security definer set search_path to 'public' as $$
begin
  perform public.admin_exiger(1);
  return query select e.id, e.annonce, e.cible, e.jours, e.par_nom, e.le, e.vises, e.ok, e.echecs,
      (select count(*)::int from prive.push_recus r where r.envoi = e.id and r.ouvert_le is not null), e.fini_le is not null
    from prive.push_envois e order by e.le desc limit 300;
end $$;

-- fonction serveur « notif » seulement (clé de service) : prépare un envoi
-- p_par = le chef d'agence vérifié par la fonction. Une annonce n'est jamais envoyée deux fois au même appareil.
create or replace function public.push_preparer(p_annonce bigint, p_cible text, p_jours int, p_par uuid)
returns json language plpgsql security definer set search_path to 'public' as $$
declare a prive.annonces; e prive.push_envois; c text := p_cible; qui text; L json;
begin
  if coalesce((select role from public.admins where id = p_par), '') <> 'chef' then raise exception 'niveau'; end if;
  select * into a from prive.annonces where id = p_annonce;
  if a.id is null then raise exception 'annonce'; end if;
  if a.retire_le is not null or a.fin <= now() then raise exception 'terminee'; end if;
  if c not in ('tous', 'testeurs', 'sans_boutique', 'inactives') then raise exception 'cible'; end if;
  if a.cible = 'testeurs' then c := 'testeurs'; end if;   -- une annonce pour les testeurs ne sort pas du groupe testeurs
  if c = 'inactives' and (p_jours is null or p_jours < 1 or p_jours > 365) then raise exception 'jours'; end if;
  if exists (select 1 from prive.push_envois x where x.fini_le is null and x.le > now() - interval '10 minutes') then raise exception 'en_cours'; end if;
  select coalesce(m.nom, u.email::text) into qui from (select 1) z left join public.admins m on m.id = p_par left join auth.users u on u.id = p_par;
  insert into prive.push_envois (annonce, cible, jours, par, par_nom) values (a.id, c, case when c = 'inactives' then p_jours end, p_par, qui) returning * into e;
  insert into prive.push_recus (envoi, endpoint)
    select e.id, g.endpoint from prive.push_groupe(c, p_jours) g
    where not exists (select 1 from prive.push_recus r join prive.push_envois x on x.id = r.envoi
                      where x.annonce = a.id and r.endpoint = g.endpoint and r.etat = 'ok');
  update prive.push_envois set vises = (select count(*) from prive.push_recus where envoi = e.id) where id = e.id;
  if not exists (select 1 from prive.push_recus where envoi = e.id) then raise exception 'personne'; end if;
  insert into prive.journal(par, par_role, par_nom, action, cible) values (p_par, 'chef', qui, 'notification', left(e.id || ' · ' || c || ' · ' || a.titre, 80));
  select json_agg(json_build_object('endpoint', s.endpoint, 'p256dh', s.p256dh, 'auth', s.auth)) into L
    from prive.push_recus r join prive.push_abos s on s.endpoint = r.endpoint where r.envoi = e.id;
  return json_build_object('envoi', e.id, 'cible', c, 'titre', a.titre, 'texte', a.texte, 'important', a.important, 'annonce', a.id, 'liste', coalesce(L, '[]'::json));
end $$;

-- fonction serveur « notif » seulement : résultat de l'envoi ; les adresses mortes (404, 410) sont effacées
create or replace function public.push_resultat(p_envoi bigint, p_ok text[], p_echec text[], p_morts text[])
returns json language plpgsql security definer set search_path to 'public' as $$
begin
  update prive.push_recus set etat = 'ok' where envoi = p_envoi and endpoint = any(coalesce(p_ok, '{}'));
  update prive.push_recus set etat = 'echec' where envoi = p_envoi and endpoint = any(coalesce(p_echec, '{}') || coalesce(p_morts, '{}'));
  delete from prive.push_abos where endpoint = any(coalesce(p_morts, '{}'));
  update prive.push_envois set ok = (select count(*) from prive.push_recus where envoi = p_envoi and etat = 'ok'),
    echecs = (select count(*) from prive.push_recus where envoi = p_envoi and etat = 'echec'), fini_le = now() where id = p_envoi;
  return (select row_to_json(e) from prive.push_envois e where e.id = p_envoi);
end $$;

revoke all on function public.vigie_push_abo(uuid, text, text, text, text, text) from public, anon, authenticated, service_role;
revoke all on function public.vigie_push_retirer(text) from public, anon, authenticated, service_role;
revoke all on function public.vigie_push_ouvert(bigint, text) from public, anon, authenticated, service_role;
revoke all on function public.admin_push_compter() from public, anon, authenticated, service_role;
revoke all on function public.admin_push_envois() from public, anon, authenticated, service_role;
revoke all on function public.push_preparer(bigint, text, int, uuid) from public, anon, authenticated, service_role;
revoke all on function public.push_resultat(bigint, text[], text[], text[]) from public, anon, authenticated, service_role;
revoke all on function prive.push_groupe(text, int) from public, anon, authenticated, service_role;
revoke all on function prive.push_ep_ok(text) from public, anon, authenticated, service_role;
grant execute on function public.vigie_push_abo(uuid, text, text, text, text, text) to anon, authenticated;
grant execute on function public.vigie_push_retirer(text) to anon, authenticated;
grant execute on function public.vigie_push_ouvert(bigint, text) to anon, authenticated;
grant execute on function public.admin_push_compter() to authenticated;
grant execute on function public.admin_push_envois() to authenticated;
grant execute on function public.push_preparer(bigint, text, int, uuid) to service_role;
grant execute on function public.push_resultat(bigint, text[], text[], text[]) to service_role;

-- clés de notification de VIGIE (VAPID) : lues seulement par la fonction serveur « notif » (clé de service)
create table if not exists prive.push_cles (id int primary key default 1 check (id = 1), pub text not null, priv text not null, cree_le timestamptz not null default now());
create or replace function public.push_cles() returns json language sql stable security definer set search_path to 'public' as $$
  select json_build_object('pub', pub, 'priv', priv) from prive.push_cles where id = 1
$$;
revoke all on function public.push_cles() from public, anon, authenticated, service_role;
grant execute on function public.push_cles() to service_role;
-- première fois seulement : la fonction « notif » crée les clés elle-même (la clé privée ne sort jamais du serveur)
create or replace function public.push_cles_creer(p_pub text, p_priv text) returns json language plpgsql security definer set search_path to 'public' as $$
begin
  if p_pub !~ '^[A-Za-z0-9_-]{80,100}$' or p_priv !~ '^[A-Za-z0-9_-]{40,50}$' then raise exception 'cles'; end if;
  insert into prive.push_cles (id, pub, priv) values (1, p_pub, p_priv) on conflict (id) do nothing;
  return public.push_cles();
end $$;
revoke all on function public.push_cles_creer(text, text) from public, anon, authenticated, service_role;
grant execute on function public.push_cles_creer(text, text) to service_role;
