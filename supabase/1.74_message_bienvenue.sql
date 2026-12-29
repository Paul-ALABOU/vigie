-- =====================================================================
-- VIGIE 1.74 / back office 1.61 : message de bienvenue envoyé d'office (Paul, 29 déc. 2026, 15 h 12 :
-- « integre ce message au back office qu'il soit envoyé d'office des une boutique est nouvellement ouverte »)
--  * Dès qu'une boutique est créée sur le serveur (première ligne dans public.comptes), son message est préparé, une seule
--    fois par boutique, avec le texte du moment.
--  * L'appli l'affiche à la première ouverture ; il reste 30 jours dans les notifications (menu ☰), avec « Répondre sur WhatsApp ».
--  * Si la boutique n'a pas encore vu le message 10 minutes après, il part aussi en notification sur les téléphones qui l'ont
--    accepté (jamais entre 21 h et 7 h). Si elle accepte les notifications plus tard (7 jours au plus), il part à ce moment-là.
--  * Le chef d'agence change le texte ou coupe l'envoi au back office ; toute l'équipe voit qui l'a reçu.
--  * Les boutiques déjà ouvertes ne reçoivent rien, sauf si le chef d'agence le demande une par une.
-- =====================================================================

create table if not exists prive.bienvenue_reglage (
  id      int primary key default 1 check (id = 1),
  actif   boolean not null default true,
  texte   text not null check (char_length(texte) between 10 and 1000),
  maj_le  timestamptz not null default now(),
  maj_par text
);
create table if not exists prive.bienvenues (
  compte     uuid primary key references auth.users(id) on delete cascade,
  texte      text not null,
  cree_le    timestamptz not null default now(),
  par        text,                 -- vide : envoyé d'office ; sinon le membre qui l'a envoyé à une boutique déjà ouverte
  affiche_le timestamptz,          -- la fenêtre s'est ouverte dans l'appli
  lu_le      timestamptz,          -- « J'ai compris » ou « Répondre » touché
  repondu_le timestamptz           -- « Répondre sur WhatsApp » touché
);
create index if not exists bienvenues_le on prive.bienvenues (cree_le desc);
alter table prive.bienvenue_reglage enable row level security;
alter table prive.bienvenues enable row level security;
revoke all on prive.bienvenue_reglage, prive.bienvenues from public, anon, authenticated;

insert into prive.bienvenue_reglage (id, actif, texte, maj_par) values (1, true, 'Bonjour et bienvenue chez Vigie Business !

Nous sommes très heureux de compter votre boutique parmi nous. Merci pour votre confiance.

Pour bien commencer :
1. Ajoutez vos premiers articles avec leur photo et leur prix.
2. Mettez votre catalogue en ligne.
3. Partagez le lien à vos clients : ils choisissent et commandent directement sur WhatsApp.

Vous avez une question ou quelque chose vous bloque ? Répondez simplement à ce message, nous vous aiderons avec plaisir.

Nous vous souhaitons de très belles ventes !

L''équipe VIGIE', 'Paul') on conflict (id) do nothing;

-- nouveau genre dans la file des messages automatiques
alter table prive.push_auto drop constraint if exists push_auto_genre_check;
alter table prive.push_auto add constraint push_auto_genre_check check (genre in ('commande','fin','gratuit','bilan','fetes','bienvenue'));

-- ---------- création du message (une seule fois par boutique) ----------
create or replace function prive.bienvenue_creer(p_compte uuid, p_par text) returns boolean
language plpgsql security definer set search_path to 'public' as $$
declare tx text; l1 text; reste text; n int;
begin
  select texte into tx from prive.bienvenue_reglage where id = 1;
  if tx is null then return false; end if;
  insert into prive.bienvenues (compte, texte, par) values (p_compte, tx, p_par) on conflict (compte) do nothing;
  get diagnostics n = row_count;
  if n = 0 then return false; end if;
  -- notification : la première ligne en titre, la suite en texte
  l1 := trim(split_part(tx, E'\n', 1));
  reste := trim(regexp_replace(substr(tx, char_length(split_part(tx, E'\n', 1)) + 1), '\s+', ' ', 'g'));
  insert into prive.push_auto (compte, genre, cle, titre, texte, ecran, pas_avant, expire_le)
  values (p_compte, 'bienvenue', 'bienv:' || p_compte, left(l1, 80), coalesce(nullif(left(reste, 600), ''), l1), 'dash',
          prive.push_matin(now() + interval '10 minutes'), now() + interval '7 days')
  on conflict (cle) do nothing;
  return true;
end $$;

create or replace function prive.bienvenue_trg() returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if exists (select 1 from prive.bienvenue_reglage where id = 1 and actif) then perform prive.bienvenue_creer(new.id, null); end if;
  return new;
exception when others then return new;  -- la boutique s'ouvre toujours, même si le message échoue
end $$;
drop trigger if exists bienvenue on public.comptes;
create trigger bienvenue after insert on public.comptes for each row execute function prive.bienvenue_trg();

-- la vendeuse accepte les notifications après coup : le message pas encore vu repart
create or replace function prive.bienvenue_abo_trg() returns trigger language plpgsql security definer set search_path to 'public' as $$
declare k uuid;
begin
  k := coalesce(new.compte, (select i.compte from public.installs i where i.id = new.install));
  if k is not null then
    update prive.push_auto a set etat = 'attente', motif = null, pas_avant = prive.push_matin(now() + interval '2 minutes')
     where a.compte = k and a.genre = 'bienvenue' and a.etat = 'saute' and a.motif = 'pas_abonne' and a.expire_le > now()
       and not exists (select 1 from prive.bienvenues b where b.compte = k and b.affiche_le is not null);
  end if;
  return new;
exception when others then return new;
end $$;
drop trigger if exists bienvenue_abo on prive.push_abos;
create trigger bienvenue_abo after insert or update on prive.push_abos for each row execute function prive.bienvenue_abo_trg();

-- ---------- envoi : même fonction qu'en 1.59, avec la bienvenue déjà vue laissée de côté ----------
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
    -- 1.74 : bienvenue déjà vue dans l'appli : la notification ne sert plus à rien
    if r.genre = 'bienvenue' and exists (select 1 from prive.bienvenues v where v.compte = r.compte and v.affiche_le is not null) then
      update prive.push_auto set etat = 'saute', motif = 'deja_vu' where id = r.id; continue; end if;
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

-- ---------- appli : lire le message de sa boutique, et dire ce qui a été fait ----------
create or replace function public.vigie_bienvenue(p_etape text default null) returns json
language plpgsql security definer set search_path to 'public' as $$
declare me uuid := auth.uid(); b prive.bienvenues;
begin
  if me is null then return null; end if;
  if coalesce((select s.statut from prive.statuts s where s.compte = me), 'actif') = 'inactif' then return null; end if;
  if p_etape is not null then
    update prive.bienvenues set
      affiche_le = coalesce(affiche_le, now()),
      lu_le      = case when p_etape in ('lu', 'repondu') then coalesce(lu_le, now()) else lu_le end,
      repondu_le = case when p_etape = 'repondu' then coalesce(repondu_le, now()) else repondu_le end
     where compte = me and p_etape in ('affiche', 'lu', 'repondu');
  end if;
  select * into b from prive.bienvenues where compte = me and cree_le > now() - interval '30 days';
  if b.compte is null then return null; end if;
  return json_build_object('texte', b.texte, 'le', b.cree_le, 'vu', b.affiche_le is not null, 'lu', b.lu_le is not null,
    'serie', (select a.serie from prive.acces a where a.compte = me),
    'whatsapp', (select r.valeur from prive.reglages r where r.cle = 'whatsapp_verif'));
end $$;

-- ---------- back office ----------
-- le texte, l'interrupteur et les boutiques ouvertes depuis 60 jours avec l'état de leur message (toute l'équipe)
create or replace function public.admin_bienvenue() returns json language plpgsql stable security definer set search_path to 'public' as $$
begin
  perform public.admin_exiger(1);
  return json_build_object(
    'reglage', (select json_build_object('actif', r.actif, 'texte', r.texte, 'maj_le', r.maj_le, 'maj_par', r.maj_par) from prive.bienvenue_reglage r where r.id = 1),
    'liste', (select coalesce(json_agg(z order by z.ouverte_le desc), '[]') from (
      select c.id, a.serie, c.boutique, c.tel, c.cree_le ouverte_le,
             coalesce((select s.statut from prive.statuts s where s.compte = c.id), 'actif') statut,
             b.cree_le envoye_le, b.par, b.affiche_le, b.lu_le, b.repondu_le, b.texte,
             p.etat push_etat, p.motif push_motif, p.envoye_le push_le,
             e.id echange, e.le whatsapp_le, e.par_nom whatsapp_par
        from public.comptes c
        left join prive.acces a on a.compte = c.id
        left join prive.bienvenues b on b.compte = c.id
        left join prive.push_auto p on p.cle = 'bienv:' || c.id
        left join lateral (select x.id, x.le, x.par_nom from prive.echanges x where x.relance = 'bienv:' || c.id order by x.le desc limit 1) e on true
       where c.cree_le > now() - interval '60 days' or b.compte is not null
       order by c.cree_le desc limit 300) z));
end $$;

-- changer le texte ou l'interrupteur (chef d'agence seulement) ; les messages déjà envoyés gardent leur texte
create or replace function public.admin_bienvenue_regler(p_texte text, p_actif boolean) returns boolean
language plpgsql security definer set search_path to 'public' as $$
declare t text; o prive.bienvenue_reglage; qui text;
begin
  perform public.admin_exiger(3);
  t := trim(both E' \n' from regexp_replace(replace(coalesce(p_texte, ''), E'\r', ''), '[<>]', '', 'g'));
  if char_length(t) < 10 then raise exception 'court'; end if;
  if char_length(t) > 1000 then raise exception 'long'; end if;
  if char_length(split_part(t, E'\n', 1)) > 80 then raise exception 'titre_long'; end if;
  if p_actif is null then raise exception 'actif'; end if;
  select * into o from prive.bienvenue_reglage where id = 1;
  select coalesce(m.nom, u.email::text) into qui from (select 1) x left join public.admins m on m.id = auth.uid() left join auth.users u on u.id = auth.uid();
  insert into prive.bienvenue_reglage (id, actif, texte, maj_le, maj_par) values (1, p_actif, t, now(), qui)
    on conflict (id) do update set actif = excluded.actif, texte = excluded.texte, maj_le = now(), maj_par = excluded.maj_par;
  if o.texte is distinct from t then perform public.admin_noter('bienvenue_texte', left(split_part(t, E'\n', 1), 60)); end if;
  if o.actif is distinct from p_actif then perform public.admin_noter('bienvenue_' || case when p_actif then 'marche' else 'arret' end, ''); end if;
  return true;
end $$;

-- l'envoyer dans l'appli à une boutique déjà ouverte (chef d'agence seulement, une par une, une seule fois)
create or replace function public.admin_bienvenue_envoyer(p_compte uuid) returns boolean
language plpgsql security definer set search_path to 'public' as $$
declare qui text; s text;
begin
  perform public.admin_exiger(3);
  if not exists (select 1 from public.comptes c where c.id = p_compte) then raise exception 'compte'; end if;
  if coalesce((select x.statut from prive.statuts x where x.compte = p_compte), 'actif') = 'inactif' then raise exception 'inactif'; end if;
  select coalesce(m.nom, u.email::text, 'VIGIE') into qui from (select 1) x left join public.admins m on m.id = auth.uid() left join auth.users u on u.id = auth.uid();
  if not prive.bienvenue_creer(p_compte, qui) then raise exception 'deja'; end if;
  select serie into s from prive.acces where compte = p_compte;
  perform public.admin_noter('bienvenue_envoyee', s);
  return true;
end $$;

-- ---------- droits ----------
revoke all on function prive.bienvenue_creer(uuid, text) from public, anon, authenticated, service_role;
revoke all on function prive.bienvenue_trg() from public, anon, authenticated, service_role;
revoke all on function prive.bienvenue_abo_trg() from public, anon, authenticated, service_role;
revoke all on function public.vigie_bienvenue(text) from public, anon, authenticated, service_role;
revoke all on function public.admin_bienvenue() from public, anon, authenticated, service_role;
revoke all on function public.admin_bienvenue_regler(text, boolean) from public, anon, authenticated, service_role;
revoke all on function public.admin_bienvenue_envoyer(uuid) from public, anon, authenticated, service_role;
revoke all on function public.push_auto_preparer() from public, anon, authenticated, service_role;
grant execute on function public.vigie_bienvenue(text) to authenticated;
grant execute on function public.admin_bienvenue() to authenticated;
grant execute on function public.admin_bienvenue_regler(text, boolean) to authenticated;
grant execute on function public.admin_bienvenue_envoyer(uuid) to authenticated;
grant execute on function public.push_auto_preparer() to service_role;
