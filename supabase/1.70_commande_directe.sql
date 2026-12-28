-- VIGIE 1.70 : la commande va directement chez le vendeur (demande de Paul, 28 déc. 2026, 10 h 20)
-- Appliqué le 28 déc. 2026, avant la mise en ligne de l'appli 1.70.0.
-- Ordre : 1) ce fichier ; 2) fonction « compte » (1.70_fonction_compte_ajout.ts) ; 3) livre/, index.html, confidentialite/.
--
-- Ce qui change : une commande validée garde aussi, 30 jours, le numéro WhatsApp de la cliente, pour que LE VENDEUR de ce
-- catalogue puisse lui répondre. Le back office ne le montre pas. Aucune fonction ouverte au public ne relit une commande.
-- L'ancienne fonction catalogue_commande reste en place pour les pages de catalogue déjà ouvertes chez des clientes.
begin;

alter table prive.cat_commandes
  add column if not exists jeton text,        -- secret tiré par le téléphone de la cliente : lui seul peut dire « envoyée » ou « annulée »
  add column if not exists ref text,          -- 4 premiers signes du jeton, écrits aussi dans le message WhatsApp (« Commande K7P4 »)
  add column if not exists tel text,          -- numéro WhatsApp de la cliente, effacé après 30 jours
  add column if not exists etat text,         -- ouverte (WhatsApp ouvert, envoi pas confirmé), envoyee (dit la cliente), acceptee, retiree
  add column if not exists num text,          -- n° de la commande créée dans l'appli du vendeur (CMD-…)
  add column if not exists traite_le timestamptz;
alter table prive.cat_commandes drop constraint if exists cat_commandes_etat;
alter table prive.cat_commandes add constraint cat_commandes_etat check (etat is null or etat in ('ouverte', 'envoyee', 'acceptee', 'retiree'));
create unique index if not exists cat_commandes_jeton on prive.cat_commandes (jeton) where jeton is not null;
create index if not exists cat_commandes_compte on prive.cat_commandes (compte, quand) where jeton is not null;

-- commandes annulées par la cliente ou signalées fausses par le vendeur : sorties des compteurs, gardées 90 jours sans contenu,
-- pour les limites et pour refuser un numéro signalé (empreinte illisible, jamais le numéro)
create table if not exists prive.cat_commandes_ecartees (
  id bigint primary key, catalogue text not null, compte uuid, quand timestamptz not null, ip_h text, tel_h text, jeton text,
  motif text not null check (motif in ('annulee', 'fausse')), le timestamptz not null default now()
);
create index if not exists cat_ecartees_ip on prive.cat_commandes_ecartees (ip_h, quand);
create index if not exists cat_ecartees_tel on prive.cat_commandes_ecartees (compte, tel_h) where motif = 'fausse';
alter table prive.cat_commandes_ecartees enable row level security;
revoke all on prive.cat_commandes_ecartees from public, anon, authenticated;

create or replace function prive.cmd_ecarter(p_id bigint, p_motif text) returns void
  language plpgsql security definer set search_path to 'public' as $$
begin
  insert into prive.cat_commandes_ecartees (id, catalogue, compte, quand, ip_h, tel_h, jeton, motif)
    select m.id, m.catalogue, m.compte, m.quand, m.ip_h, prive.tel_empreinte(m.tel), m.jeton, p_motif from prive.cat_commandes m where m.id = p_id
    on conflict (id) do nothing;
  delete from prive.cat_commandes where id = p_id;
  delete from prive.push_auto where cle = 'cmd:' || p_id and etat = 'attente';
end $$;
revoke all on function prive.cmd_ecarter(bigint, text) from public;

-- appelée par le catalogue en ligne, sans connexion, quand la cliente touche « Valider ma commande »
create or replace function public.catalogue_commander(p_id text, p_articles jsonb, p_tel text, p_jeton text, p_ref text default null)
returns json language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues; e jsonb; v_a jsonb := '[]'::jsonb; v_nb int := 0; v_mt bigint := 0; v_q int; v_p bigint;
        v_ref text; v_hd json; v_ip text; v_ih text; v_tel text := regexp_replace(coalesce(p_tel, ''), '\D', '', 'g'); v_th text;
begin
  if coalesce(p_id, '') !~ '^[a-z0-9]{12}$' then return json_build_object('err', 'catalogue'); end if;
  if coalesce(p_jeton, '') !~ '^[2-9a-hjkmnp-z]{24}$' then return json_build_object('err', 'jeton'); end if;
  if length(v_tel) = 10 then v_tel := '225' || v_tel; end if;
  if v_tel !~ '^\d{11,15}$' then return json_build_object('err', 'tel'); end if;
  -- déjà reçue (le téléphone renvoie ce qu'il n'est pas sûr d'avoir transmis)
  if exists (select 1 from prive.cat_commandes where jeton = p_jeton) or exists (select 1 from prive.cat_commandes_ecartees where jeton = p_jeton) then
    return json_build_object('ok', true, 'deja', true);
  end if;
  select * into c from public.catalogues where id = p_id;
  if not found or c.bloque or prive.cat_etat(c) <> 'valable' or prive.statut_de(c.compte) = 'inactif' then
    return json_build_object('err', 'catalogue');
  end if;
  if p_articles is null or jsonb_typeof(p_articles) <> 'array' or jsonb_array_length(p_articles) not between 1 and 200 then
    return json_build_object('err', 'articles');
  end if;
  for e in select * from jsonb_array_elements(p_articles) loop
    if jsonb_typeof(e) <> 'object' or coalesce(e ->> 'f', '') !~ '^REF-\d{3,5}$'
       or coalesce(e ->> 'q', '') !~ '^\d{1,2}$' or coalesce(e ->> 'p', '') !~ '^\d{1,9}$' then
      return json_build_object('err', 'articles');
    end if;
    v_q := (e ->> 'q')::int; v_p := (e ->> 'p')::bigint;
    if v_q < 1 then return json_build_object('err', 'articles'); end if;
    v_a := v_a || jsonb_build_object('f', e ->> 'f', 'n', left(regexp_replace(coalesce(e ->> 'n', e ->> 'f'), '[\x01-\x1f<>]', '', 'g'), 60), 'q', v_q, 'p', v_p);
    v_nb := v_nb + v_q; v_mt := v_mt + v_q * v_p;
  end loop;
  v_ref := case when upper(coalesce(p_ref, '')) ~ '^VIGIE-C-[0-9A-F]{8}$' then upper(p_ref) end;
  begin v_hd := nullif(current_setting('request.headers', true), '')::json; exception when others then v_hd := null; end;
  v_ip := coalesce(v_hd ->> 'cf-connecting-ip', v_hd ->> 'x-real-ip');
  v_ih := case when v_ip is not null then left(md5('vigie-commande:' || v_ip), 16) end;
  v_th := prive.tel_empreinte(v_tel);
  -- numéro signalé « fausse commande » par ce vendeur, il y a moins de 90 jours
  if exists (select 1 from prive.cat_commandes_ecartees x where x.compte = c.compte and x.motif = 'fausse' and x.tel_h = v_th and x.le > now() - interval '90 days') then
    return json_build_object('err', 'refus');
  end if;
  -- limites par jour : 20 par appareil, 10 par numéro et par boutique, 300 par catalogue (annulées comprises)
  if (v_ih is not null and (select count(*) from prive.cat_commandes m where m.ip_h = v_ih and m.quand > now() - interval '1 day')
        + (select count(*) from prive.cat_commandes_ecartees m where m.ip_h = v_ih and m.quand > now() - interval '1 day') >= 20)
     or (select count(*) from prive.cat_commandes m where m.compte = c.compte and m.tel = v_tel and m.quand > now() - interval '1 day')
        + (select count(*) from prive.cat_commandes_ecartees m where m.compte = c.compte and m.tel_h = v_th and m.quand > now() - interval '1 day') >= 10
     or (select count(*) from prive.cat_commandes m where m.catalogue = p_id and m.quand > now() - interval '1 day')
        + (select count(*) from prive.cat_commandes_ecartees m where m.catalogue = p_id and m.quand > now() - interval '1 day') >= 300 then
    return json_build_object('err', 'trop');
  end if;
  insert into prive.cat_commandes (catalogue, serie, compte, articles, nb, montant, ip_h, assistee, jeton, ref, tel, etat)
    values (p_id, c.serie, c.compte, v_a, v_nb, v_mt, v_ih, v_ref, p_jeton, upper(left(p_jeton, 4)), v_tel, 'ouverte')
    on conflict do nothing;
  return json_build_object('ok', true);
end $$;
revoke all on function public.catalogue_commander(text, jsonb, text, text, text) from public;
grant execute on function public.catalogue_commander(text, jsonb, text, text, text) to anon, authenticated;

-- la cliente répond « Oui, c'est envoyé » ou annule ; seul son téléphone connaît le jeton. La réponse ne dit rien de la commande.
create or replace function public.catalogue_commande_etat(p_jeton text, p_etat text) returns json
  language plpgsql security definer set search_path to 'public' as $$
declare v_id bigint;
begin
  if coalesce(p_jeton, '') !~ '^[2-9a-hjkmnp-z]{24}$' or coalesce(p_etat, '') not in ('envoyee', 'annulee') then return json_build_object('err', 'donnees'); end if;
  select id into v_id from prive.cat_commandes where jeton = p_jeton and etat in ('ouverte', 'envoyee') and quand > now() - interval '3 days' for update;
  if v_id is not null then
    if p_etat = 'annulee' then perform prive.cmd_ecarter(v_id, 'annulee'); else update prive.cat_commandes set etat = 'envoyee' where id = v_id; end if;
  end if;
  return json_build_object('ok', true);
end $$;
revoke all on function public.catalogue_commande_etat(text, text) from public;
grant execute on function public.catalogue_commande_etat(text, text) to anon, authenticated;

-- lues et traitées par le vendeur connecté, à travers la fonction « compte » (qui vérifie sa session)
create or replace function public.vg_cmd_liste(p_compte uuid) returns json
  language sql stable security definer set search_path to 'public' as $$
  select coalesce(json_agg(json_build_object('id', m.id, 'ref', m.ref, 'tel', m.tel, 'quand', m.quand, 'serie', m.serie, 'catalogue', m.catalogue,
      'etat', m.etat, 'num', m.num, 'articles', m.articles) order by m.quand desc), '[]'::json)
    from (select * from prive.cat_commandes x where x.compte = p_compte and x.jeton is not null and x.quand > now() - interval '60 days' order by x.quand desc limit 100) m $$;
create or replace function public.vg_cmd_traiter(p_compte uuid, p_id bigint, p_etat text, p_num text default null) returns json
  language plpgsql security definer set search_path to 'public' as $$
begin
  if coalesce(p_etat, '') not in ('acceptee', 'retiree', 'fausse') then return json_build_object('err', 'donnees'); end if;
  perform 1 from prive.cat_commandes where id = p_id and compte = p_compte and jeton is not null for update;
  if not found then return json_build_object('err', 'introuvable'); end if;
  if p_etat = 'fausse' then perform prive.cmd_ecarter(p_id, 'fausse');
  else update prive.cat_commandes set etat = p_etat, num = left(regexp_replace(coalesce(p_num, ''), '[^A-Za-z0-9-]', '', 'g'), 20), traite_le = now() where id = p_id; end if;
  return json_build_object('ok', true);
end $$;
revoke all on function public.vg_cmd_liste(uuid), public.vg_cmd_traiter(uuid, bigint, text, text) from public, anon, authenticated;
grant execute on function public.vg_cmd_liste(uuid), public.vg_cmd_traiter(uuid, bigint, text, text) to service_role;

-- l'état du compte dit aussi combien de commandes attendent (point rouge et ligne sur l'accueil de l'appli)
create or replace function public.vg_etat(p_compte uuid) returns json
  language sql stable security definer set search_path to 'public' as $$
  select json_build_object(
    'verifie', coalesce((select a.tel_verifie from prive.acces a where a.compte = p_compte), false),
    'rdv', (select count(*) from prive.rdv r where r.compte = p_compte and prive.rdv_vivant(r)),
    'cmd', (select count(*) from prive.cat_commandes m where m.compte = p_compte and m.jeton is not null and m.etat in ('ouverte', 'envoyee') and m.quand > now() - interval '60 days'),
    'horaires', exists (select 1 from prive.horaires h where h.compte = p_compte and h.jours <> '{}'::jsonb)) $$;

-- notification : elle ne promet plus que le message WhatsApp est arrivé, et elle ouvre la page Commandes
create or replace function prive.push_cmd_trg() returns trigger
  language plpgsql security definer set search_path to 'public' as $$
begin
  if new.compte is null then return new; end if;
  insert into prive.push_auto (compte, genre, cle, titre, texte, ecran, donnees, pas_avant, expire_le)
  values (new.compte, 'commande', 'cmd:' || new.id,
    'Nouvelle commande · ' || prive.push_f(new.montant),
    'Un client a validé un panier de ' || coalesce(new.nb, 0) || ' article' || case when coalesce(new.nb, 0) > 1 then 's' else '' end
      || ' (' || prive.push_f(new.montant) || ') sur votre catalogue ' || coalesce(new.serie, '')
      || case when new.jeton is null then '. Sa commande arrive sur votre WhatsApp.' else '. Touchez pour voir les photos et lui répondre.' end,
    case when new.jeton is null then 'catalogue' else 'commandes' end, jsonb_build_object('nb', new.nb, 'montant', new.montant, 'serie', new.serie),
    prive.push_matin(now()), now() + interval '2 days')
  on conflict (cle) do nothing;
  return new;
exception when others then return new;
end $$;

-- 30 jours après la commande : numéro de la cliente et adresse hachée effacés ; 90 jours : traces des commandes écartées effacées
create or replace function prive.cmd_oublier() returns integer
  language plpgsql security definer set search_path to 'public' as $$
declare n int;
begin
  update prive.cat_commandes set tel = null, ip_h = null where tel is not null and quand < now() - interval '30 days';
  get diagnostics n = row_count;
  delete from prive.cat_commandes_ecartees where le < now() - interval '90 days';
  return n;
end $$;
revoke all on function prive.cmd_oublier() from public;
select cron.schedule('vigie-commandes-oubli', '20 3 * * *', 'select prive.cmd_oublier()');

commit;
