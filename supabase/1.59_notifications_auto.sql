-- VIGIE 1.59 : notifications automatiques de la boutique (Paul, 22 déc. 13 h 32 : choix 1, 3, 4, 8 et 9)
--  1. commande : une cliente valide un panier sur un catalogue (prive.cat_commandes)  -> tout de suite (7 h - 21 h)
--  3. fin      : un catalogue payé ou gratuit s'arrête dans 2 jours au plus            -> chaque jour à 9 h
--  4. gratuit  : le catalogue gratuit est de nouveau possible (30 jours, pas les comptes Testeur) -> chaque jour à 9 h
--  8. bilan    : le dimanche à 18 h (paniers validés de la semaine ; ventes et crédits restent sur le téléphone, chiffrés)
--  9. fetes    : message de fêtes, préparé seulement par le chef d'agence (admin_push_fetes) ; rien ne part tout seul
-- Règles : rien entre 21 h et 7 h (heure d'Abidjan = UTC) ; hors commandes, au plus 1 message par jour et 3 par 7 jours
-- par boutique ; chaque vendeuse coupe ce qu'elle veut dans Paramètres ; boutique « Inactif » : rien ; un message
-- n'est jamais envoyé deux fois (clé unique). Envoi par la fonction serveur « notif » (action « auto »), réveillée
-- chaque minute par pg_cron seulement s'il y a quelque chose à envoyer.

-- ---------- préférences de la vendeuse (par boutique) ----------
create table if not exists prive.push_prefs (
  compte    uuid primary key,
  commandes boolean not null default true,
  fins      boolean not null default true,
  gratuit   boolean not null default true,
  bilan     boolean not null default true,
  conseils  boolean not null default true,
  maj_le    timestamptz not null default now()
);

-- ---------- file des messages automatiques ----------
create table if not exists prive.push_auto (
  id         bigserial primary key,
  compte     uuid not null,
  genre      text not null check (genre in ('commande','fin','gratuit','bilan','fetes')),
  cle        text not null unique,
  titre      text not null,
  texte      text not null,
  ecran      text not null,
  donnees    jsonb,
  cree_le    timestamptz not null default now(),
  pas_avant  timestamptz not null default now(),
  expire_le  timestamptz,
  etat       text not null default 'attente' check (etat in ('attente','envoi','envoye','saute','expire','groupe')),
  motif      text,
  groupe_de  bigint,
  envoye_le  timestamptz,
  vises      int not null default 0,
  ok         int not null default 0,
  echecs     int not null default 0
);
create index if not exists push_auto_attente on prive.push_auto(etat, pas_avant) where etat in ('attente','envoi');
create index if not exists push_auto_compte on prive.push_auto(compte, genre, envoye_le);
create table if not exists prive.push_auto_recus (
  auto      bigint not null references prive.push_auto(id) on delete cascade,
  endpoint  text not null,
  etat      text not null default 'envoi',
  ouvert_le timestamptz,
  primary key (auto, endpoint)
);
-- secret partagé entre pg_cron et la fonction « notif » (jamais lu par l'appli ni le back office)
create table if not exists prive.push_auto_cle (id int primary key default 1 check (id = 1), secret text not null);
insert into prive.push_auto_cle (id, secret) values (1, encode(extensions.gen_random_bytes(32), 'hex')) on conflict (id) do nothing;

-- ---------- outils ----------
-- heure d'Abidjan (UTC+0, pas d'heure d'été)
create or replace function prive.push_nuit(t timestamptz) returns boolean language sql immutable as $$
  select extract(hour from t at time zone 'Africa/Abidjan') >= 21 or extract(hour from t at time zone 'Africa/Abidjan') < 7
$$;
-- prochain moment permis (7 h le lendemain matin si c'est la nuit)
create or replace function prive.push_matin(t timestamptz) returns timestamptz language sql immutable as $$
  select case when not prive.push_nuit(t) then t
    when extract(hour from t at time zone 'Africa/Abidjan') >= 21
      then ((t at time zone 'Africa/Abidjan')::date + 1 + time '07:00') at time zone 'Africa/Abidjan'
    else ((t at time zone 'Africa/Abidjan')::date + time '07:00') at time zone 'Africa/Abidjan' end
$$;
create or replace function prive.push_f(n bigint) returns text language sql immutable as $$
  select replace(to_char(coalesce(n,0), 'FM999G999G999'), ',', ' ') || ' F'
$$;
create or replace function prive.push_jour(t timestamptz) returns text language sql immutable as $$
  select (array['dimanche','lundi','mardi','mercredi','jeudi','vendredi','samedi'])[extract(dow from t at time zone 'Africa/Abidjan')::int + 1]
      || ' ' || extract(day from t at time zone 'Africa/Abidjan')::int
      || case when extract(day from t at time zone 'Africa/Abidjan') = 1 then 'er' else '' end || ' '
      || (array['janvier','février','mars','avril','mai','juin','juillet','août','septembre','octobre','novembre','décembre'])[extract(month from t at time zone 'Africa/Abidjan')::int]
$$;
-- appareils abonnés d'une boutique
create or replace function prive.push_abos_de(p_compte uuid) returns setof prive.push_abos language sql stable as $$
  select a.* from prive.push_abos a left join public.installs i on i.id = a.install
   where coalesce(a.compte, i.compte) = p_compte
$$;

-- ---------- 1. commande : dès qu'une cliente valide un panier ----------
create or replace function prive.push_cmd_trg() returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if new.compte is null then return new; end if;
  insert into prive.push_auto (compte, genre, cle, titre, texte, ecran, donnees, pas_avant, expire_le)
  values (new.compte, 'commande', 'cmd:' || new.id,
    'Nouvelle commande · ' || prive.push_f(new.montant),
    'Une cliente a validé un panier de ' || coalesce(new.nb, 0) || ' article' || case when coalesce(new.nb, 0) > 1 then 's' else '' end
      || ' (' || prive.push_f(new.montant) || ') sur votre catalogue ' || coalesce(new.serie, '') || '. Sa commande arrive sur votre WhatsApp.',
    'catalogue', jsonb_build_object('nb', new.nb, 'montant', new.montant, 'serie', new.serie),
    prive.push_matin(now()), now() + interval '2 days')
  on conflict (cle) do nothing;
  return new;
exception when others then return new;  -- la commande passe toujours, même si la notification échoue
end $$;
drop trigger if exists push_cmd on prive.cat_commandes;
create trigger push_cmd after insert on prive.cat_commandes for each row execute function prive.push_cmd_trg();

-- ---------- 3 et 4 : chaque jour à 9 h ----------
create or replace function prive.push_planifier_jour() returns int language plpgsql security definer set search_path to 'public' as $$
declare n int := 0; k int; r record;
begin
  -- 3. fin de catalogue (payé ou gratuit, encore valable, s'arrête dans les 2 jours) ; plusieurs catalogues = un seul message
  for r in
    select c.compte, min(prive.cat_fin(c)) fin, count(*) nb,
           string_agg(c.id || '@' || to_char(prive.cat_fin(c), 'YYYYMMDD'), ',' order by c.id) ids,
           (array_agg(c.serie order by prive.cat_fin(c)))[1] serie,
           bool_and(c.gratuit) tous_gratuits
      from public.catalogues c
     where c.supprime_le is null and c.statut in ('paye', 'gratuit') and c.compte is not null
       and prive.cat_etat(c) = 'valable'
       and prive.cat_fin(c) > now() + interval '6 hours' and prive.cat_fin(c) <= now() + interval '2 days 6 hours'
       and not exists (select 1 from prive.push_auto x where x.genre = 'fin' and x.donnees->'cats' ? (c.id || '@' || to_char(prive.cat_fin(c), 'YYYYMMDD')))
     group by c.compte
  loop
    insert into prive.push_auto (compte, genre, cle, titre, texte, ecran, donnees, pas_avant, expire_le)
    values (r.compte, 'fin', 'fin:' || md5(r.ids),
      case when r.nb > 1 then r.nb || ' catalogues s''arrêtent bientôt' else 'Votre catalogue s''arrête bientôt' end,
      case when r.nb > 1 then r.nb || ' de vos catalogues s''arrêtent à partir du ' || prive.push_jour(r.fin)
           else 'Votre catalogue ' || coalesce(r.serie, '') || ' s''arrête le ' || prive.push_jour(r.fin) end
        || '. Après, vos clientes ne pourront plus commander dessus. '
        || case when r.tous_gratuits and coalesce(prive.gratuit_bloque(r.compte, null), now()) <= r.fin + interval '1 hour'
                then 'Le jour même, vous pourrez en créer un nouveau, gratuit.'
                else 'Créez le suivant pour continuer à vendre.' end,
      'catalogue', jsonb_build_object('cats', to_jsonb(string_to_array(r.ids, ',')), 'fin', r.fin, 'nb', r.nb),
      prive.push_matin(now()), r.fin)
    on conflict (cle) do nothing;
    get diagnostics k = row_count; n := n + k;
  end loop;

  -- 4. catalogue gratuit de nouveau possible (30 jours après le dernier ; pas les comptes Testeur, sans limite)
  for r in
    select g.compte, g.id, g.cree_le from (
      select distinct on (x.compte) x.compte, x.id, x.cree_le from public.catalogues x
       where x.gratuit and x.compte is not null order by x.compte, x.cree_le desc) g
     where g.cree_le + interval '30 days' <= now() and g.cree_le + interval '33 days' > now()
       and not exists (select 1 from prive.comptes_test t where t.compte = g.compte)
       and not exists (select 1 from prive.statuts s where s.compte = g.compte and s.statut = 'testeur')
       and prive.gratuit_bloque(g.compte, null) is null
  loop
    insert into prive.push_auto (compte, genre, cle, titre, texte, ecran, pas_avant, expire_le)
    values (r.compte, 'gratuit', 'gratuit:' || r.id,
      'Votre catalogue gratuit est prêt',
      'Vous pouvez de nouveau créer un catalogue gratuit. Ajoutez vos nouveautés et envoyez-le à vos clientes sur WhatsApp.',
      'catalogue', prive.push_matin(now()), now() + interval '3 days')
    on conflict (cle) do nothing;
    get diagnostics k = row_count; n := n + k;
  end loop;
  return n;
end $$;

-- ---------- 8. bilan du dimanche à 18 h ----------
-- Les ventes et les crédits sont chiffrés sur le téléphone : le serveur ne les lit pas. Le message dit seulement
-- les paniers validés sur les catalogues cette semaine ; l'appli s'ouvre sur le bilan complet.
create or replace function prive.push_planifier_bilan() returns int language plpgsql security definer set search_path to 'public' as $$
declare n int := 0; k int; r record; sem text := to_char(now() at time zone 'Africa/Abidjan', 'IYYY-IW');
begin
  for r in
    select c.id compte,
           (select count(*) from prive.cat_commandes m where m.compte = c.id and m.quand > now() - interval '7 days') nb,
           (select coalesce(sum(m.montant), 0) from prive.cat_commandes m where m.compte = c.id and m.quand > now() - interval '7 days') mt
      from public.comptes c
     where c.boutique is not null and exists (select 1 from prive.push_abos_de(c.id))
  loop
    -- rien à dire à une boutique sans panier validé et sans ouverture de VIGIE depuis 14 jours
    if r.nb = 0 and coalesce((select vu_le from public.comptes where id = r.compte), now() - interval '1 year') < now() - interval '14 days' then continue; end if;
    insert into prive.push_auto (compte, genre, cle, titre, texte, ecran, donnees, pas_avant, expire_le)
    values (r.compte, 'bilan', 'bilan:' || sem || ':' || r.compte,
      'Votre bilan de la semaine',
      case when r.nb > 0 then 'Cette semaine, ' || r.nb || ' panier' || case when r.nb > 1 then 's ont' else ' a' end || ' été validé'
             || case when r.nb > 1 then 's' else '' end || ' sur vos catalogues (' || prive.push_f(r.mt::bigint) || '). '
           else '' end
        || 'Ouvrez VIGIE pour voir vos ventes, l''argent reçu et les clientes qui vous doivent de l''argent.',
      'bilan', jsonb_build_object('nb', r.nb, 'montant', r.mt),
      prive.push_matin(now()), now() + interval '20 hours')
    on conflict (cle) do nothing;
    get diagnostics k = row_count; n := n + k;
  end loop;
  return n;
end $$;

-- ---------- 9. fêtes : préparé seulement par le chef d'agence, depuis le back office ----------
create or replace function prive.push_preparer_fetes(p_par uuid) returns int language plpgsql security definer set search_path to 'public' as $$
declare n int; an text := to_char(now(), 'YYYY');
begin
  insert into prive.push_auto (compte, genre, cle, titre, texte, ecran, pas_avant, expire_le)
  select c.id, 'fetes', 'fetes:' || an || ':' || c.id,
    'Préparez votre catalogue de fêtes',
    'Noël et le Nouvel An arrivent. Mettez vos articles de fêtes dans un catalogue et envoyez-le à vos clientes sur WhatsApp.',
    'catalogue', prive.push_matin(now()), (an || '-12-31 18:00:00+00')::timestamptz
  from public.comptes c
  where c.boutique is not null and exists (select 1 from prive.push_abos_de(c.id))
  on conflict (cle) do nothing;
  get diagnostics n = row_count;
  insert into prive.journal(par, par_role, action, cible) values (p_par, 'chef', 'notification', 'fêtes · ' || n || ' boutique(s)');
  return n;
end $$;
create or replace function public.admin_push_fetes() returns json language plpgsql security definer set search_path to 'public' as $$
declare n int;
begin
  perform public.admin_exiger(3);
  if now() > (to_char(now(), 'YYYY') || '-12-31 12:00:00+00')::timestamptz or now() < (to_char(now(), 'YYYY') || '-12-01')::timestamptz then raise exception 'periode'; end if;
  n := prive.push_preparer_fetes(auth.uid());
  return json_build_object('boutiques', n);
end $$;

-- ---------- envoi : la fonction « notif » (clé de service) prend les messages prêts ----------
create or replace function public.push_auto_preparer() returns json language plpgsql security definer set search_path to 'public' as $$
declare r record; L jsonb := '[]'::jsonb; g record; ep jsonb; nb int; t text; b text;
begin
  -- envois bloqués (fonction arrêtée en route) : abandonnés après 10 minutes
  update prive.push_auto set etat = 'saute', motif = 'bloque' where etat = 'envoi' and envoye_le < now() - interval '10 minutes';
  update prive.push_auto set etat = 'expire' where etat = 'attente' and expire_le is not null and expire_le <= now();
  if prive.push_nuit(now()) then return '[]'::json; end if;
  for r in
    select a.* from prive.push_auto a
     where a.etat = 'attente' and a.pas_avant <= now()
     order by case a.genre when 'commande' then 0 when 'fin' then 1 when 'gratuit' then 2 when 'bilan' then 3 else 4 end, a.id
     limit 500
     for update skip locked
  loop
    -- déjà traité dans cette boucle (commande groupée)
    if (select etat from prive.push_auto where id = r.id) <> 'attente' then continue; end if;
    -- boutique mise « Inactif » au back office
    if exists (select 1 from prive.statuts s where s.compte = r.compte and s.statut = 'inactif') then
      update prive.push_auto set etat = 'saute', motif = 'inactif' where id = r.id; continue; end if;
    -- la vendeuse a coupé ce genre de message
    if exists (select 1 from prive.push_prefs p where p.compte = r.compte and not case r.genre
        when 'commande' then p.commandes when 'fin' then p.fins when 'gratuit' then p.gratuit when 'bilan' then p.bilan else p.conseils end) then
      update prive.push_auto set etat = 'saute', motif = 'coupe' where id = r.id; continue; end if;
    select coalesce(jsonb_agg(jsonb_build_object('endpoint', x.endpoint, 'p256dh', x.p256dh, 'auth', x.auth)), '[]'::jsonb) into ep from prive.push_abos_de(r.compte) x;
    if jsonb_array_length(ep) = 0 then update prive.push_auto set etat = 'saute', motif = 'pas_abonne' where id = r.id; continue; end if;
    t := r.titre; b := r.texte;
    if r.genre = 'commande' then
      -- au plus une notification de commande toutes les 10 minutes par boutique ; les suivantes partent ensemble
      if exists (select 1 from prive.push_auto x where x.compte = r.compte and x.genre = 'commande' and x.etat = 'envoye' and x.envoye_le > now() - interval '10 minutes') then continue; end if;
      select count(*) n, coalesce(sum((x.donnees->>'montant')::bigint), 0) m into g from prive.push_auto x
       where x.compte = r.compte and x.genre = 'commande' and x.etat = 'attente' and x.pas_avant <= now();
      if g.n > 1 then
        t := g.n || ' nouvelles commandes · ' || prive.push_f(g.m::bigint);
        b := g.n || ' paniers ont été validés sur vos catalogues (' || prive.push_f(g.m::bigint) || ' en tout). Les commandes arrivent sur votre WhatsApp.';
        update prive.push_auto set etat = 'groupe', groupe_de = r.id where compte = r.compte and genre = 'commande' and etat = 'attente' and pas_avant <= now() and id <> r.id;
      end if;
    else
      -- hors commandes : au plus 1 message par jour et 3 par 7 jours ; sinon il attend (jusqu'à sa date limite)
      select count(*) filter (where x.envoye_le > now() - interval '7 days') s7,
             count(*) filter (where (x.envoye_le at time zone 'Africa/Abidjan')::date = (now() at time zone 'Africa/Abidjan')::date) s1
        into g from prive.push_auto x where x.compte = r.compte and x.genre <> 'commande' and x.etat in ('envoye', 'envoi');
      if g.s1 >= 1 or g.s7 >= 3 then
        update prive.push_auto set pas_avant = prive.push_matin(((now() at time zone 'Africa/Abidjan')::date + 1 + time '09:00') at time zone 'Africa/Abidjan') where id = r.id;
        continue; end if;
    end if;
    update prive.push_auto set etat = 'envoi', envoye_le = now(), titre = t, texte = b, vises = jsonb_array_length(ep) where id = r.id;
    insert into prive.push_auto_recus (auto, endpoint) select r.id, e->>'endpoint' from jsonb_array_elements(ep) e on conflict do nothing;
    L := L || jsonb_build_object('id', r.id, 'genre', r.genre, 't', t, 'b', b, 'v', r.ecran, 'liste', ep);
  end loop;
  return L::json;
end $$;

create or replace function public.push_auto_resultat(p_id bigint, p_ok text[], p_echec text[], p_morts text[]) returns void
language plpgsql security definer set search_path to 'public' as $$
begin
  update prive.push_auto_recus set etat = 'ok' where auto = p_id and endpoint = any(coalesce(p_ok, '{}'));
  update prive.push_auto_recus set etat = 'echec' where auto = p_id and endpoint = any(coalesce(p_echec, '{}') || coalesce(p_morts, '{}'));
  delete from prive.push_abos where endpoint = any(coalesce(p_morts, '{}'));
  update prive.push_auto set etat = case when coalesce(array_length(p_ok, 1), 0) > 0 then 'envoye' else 'saute' end,
    motif = case when coalesce(array_length(p_ok, 1), 0) > 0 then null else 'echec' end,
    ok = coalesce(array_length(p_ok, 1), 0), echecs = coalesce(array_length(p_echec, 1), 0) + coalesce(array_length(p_morts, 1), 0)
   where id = p_id;
end $$;
create or replace function public.push_auto_verifier(p_secret text) returns boolean language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from prive.push_auto_cle where id = 1 and secret = p_secret and char_length(p_secret) = 64)
$$;

-- ---------- appli : préférences et « ouverte » ----------
create or replace function public.vigie_push_prefs(p jsonb default null) returns json language plpgsql security definer set search_path to 'public' as $$
declare me uuid := auth.uid(); r prive.push_prefs;
begin
  if me is null or not exists (select 1 from public.comptes c where c.id = me) then raise exception 'connexion'; end if;
  insert into prive.push_prefs (compte) values (me) on conflict (compte) do nothing;
  if p is not null then
    update prive.push_prefs set
      commandes = coalesce((p->>'commandes')::boolean, commandes), fins = coalesce((p->>'fins')::boolean, fins),
      gratuit = coalesce((p->>'gratuit')::boolean, gratuit), bilan = coalesce((p->>'bilan')::boolean, bilan),
      conseils = coalesce((p->>'conseils')::boolean, conseils), maj_le = now()
     where compte = me;
  end if;
  select * into r from prive.push_prefs where compte = me;
  return json_build_object('commandes', r.commandes, 'fins', r.fins, 'gratuit', r.gratuit, 'bilan', r.bilan, 'conseils', r.conseils);
end $$;
create or replace function public.vigie_push_auto_ouvert(p_auto bigint, p_endpoint text) returns void
language sql security definer set search_path to 'public' as $$
  update prive.push_auto_recus set ouvert_le = coalesce(ouvert_le, now()) where auto = p_auto and endpoint = p_endpoint
$$;

-- ---------- back office : ce qui est parti (toute l'équipe) ----------
create or replace function public.admin_push_auto() returns json language plpgsql stable security definer set search_path to 'public' as $$
begin
  perform public.admin_exiger(1);
  return json_build_object(
    'genres', (select coalesce(json_agg(z order by z.genre), '[]') from (
       select a.genre,
              count(*) filter (where a.etat = 'envoye') envoyes,
              count(*) filter (where a.etat = 'attente') en_attente,
              count(*) filter (where a.etat = 'saute' and a.motif = 'pas_abonne') pas_abonnes,
              count(*) filter (where a.etat = 'saute' and a.motif = 'coupe') coupes,
              (select count(distinct r.auto) from prive.push_auto_recus r join prive.push_auto y on y.id = r.auto where y.genre = a.genre and r.ouvert_le is not null and y.cree_le > now() - interval '30 days') ouverts
         from prive.push_auto a where a.cree_le > now() - interval '30 days' group by a.genre) z),
    'fetes', (select count(*) from prive.push_auto where genre = 'fetes' and cree_le > now() - interval '60 days'),
    'fetes_possibles', (select count(*) from public.comptes c where c.boutique is not null and exists (select 1 from prive.push_abos_de(c.id))),
    'abonnees', (select count(distinct coalesce(a.compte, i.compte)) from prive.push_abos a left join public.installs i on i.id = a.install where coalesce(a.compte, i.compte) is not null));
end $$;

-- ---------- droits ----------
revoke all on function prive.push_cmd_trg() from public, anon, authenticated, service_role;
revoke all on function prive.push_planifier_jour() from public, anon, authenticated, service_role;
revoke all on function prive.push_planifier_bilan() from public, anon, authenticated, service_role;
revoke all on function prive.push_preparer_fetes(uuid) from public, anon, authenticated, service_role;
revoke all on function prive.push_abos_de(uuid) from public, anon, authenticated, service_role;
revoke all on function public.admin_push_fetes() from public, anon, authenticated, service_role;
revoke all on function public.push_auto_preparer() from public, anon, authenticated, service_role;
revoke all on function public.push_auto_resultat(bigint, text[], text[], text[]) from public, anon, authenticated, service_role;
revoke all on function public.push_auto_verifier(text) from public, anon, authenticated, service_role;
revoke all on function public.vigie_push_prefs(jsonb) from public, anon, authenticated, service_role;
revoke all on function public.vigie_push_auto_ouvert(bigint, text) from public, anon, authenticated, service_role;
revoke all on function public.admin_push_auto() from public, anon, authenticated, service_role;
grant execute on function public.admin_push_fetes() to authenticated;
grant execute on function public.admin_push_auto() to authenticated;
grant execute on function public.vigie_push_prefs(jsonb) to authenticated;
grant execute on function public.vigie_push_auto_ouvert(bigint, text) to anon, authenticated;
grant execute on function public.push_auto_preparer() to service_role;
grant execute on function public.push_auto_resultat(bigint, text[], text[], text[]) to service_role;
grant execute on function public.push_auto_verifier(text) to service_role;
