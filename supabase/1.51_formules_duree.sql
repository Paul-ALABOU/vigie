-- VIGIE 1.51 : formules par durée et actions du back office sur une boutique (demande de Paul, 18 déc. 2026, 20 h 43)
--  * Chaque formule a sa durée, payée une seule fois : gratuit 30 jours (inchangé), 2 000 F = 1 semaine,
--    3 000 F = 2 semaines, 5 000 F = 1 mois. Pendant cette durée, le catalogue se modifie et se refait sans repayer
--    (règles 1.50 inchangées : même numéro VC-, même lien).
--  * Limites de pages GARDÉES (4-8, 9-15, 16 et plus) : réponse de Paul, 18 déc. 20 h 50 « Pages gardées ».
--  * Les catalogues créés avant cette migration gardent 30 jours (duree_fixe), même s'ils sont payés plus tard.
--  * Back office (chef d'agence) : accorder une réduction en % sur le prochain catalogue payant, ajouter un
--    catalogue gratuit (sans attendre 30 jours), changer la formule d'un catalogue (offerte ou payée hors appli).
--    « Offrir un catalogue » (montant), « Supprimer » et « Prolonger » existent déjà (1.39b).
--  * Réglage « durees » : jours par tranche de « tarifs », dans le même ordre.

insert into prive.reglages values ('durees', '[30,7,14,30]') on conflict (cle) do nothing;

alter table public.catalogues add column if not exists duree_jours int;
alter table public.catalogues add column if not exists duree_fixe boolean not null default false;
alter table public.catalogues add column if not exists formule smallint;
update public.catalogues set duree_jours = coalesce(duree_jours, 30), duree_fixe = true where not duree_fixe;

alter table prive.cat_offres add column if not exists genre text not null default 'montant';
alter table prive.cat_offres add column if not exists pct smallint;
do $$ begin
  alter table prive.cat_offres add constraint cat_offres_genre check (genre in ('montant', 'reduction', 'gratuit'));
exception when duplicate_object then null; end $$;

-- tranche (0 = première) d'un nombre de pages, et durée d'une tranche
create or replace function prive.tranche(p_pages int) returns int
language sql stable set search_path = public as $$
  select coalesce((select (o - 1)::int from jsonb_array_elements((select valeur::jsonb from prive.reglages where cle = 'tarifs'))
           with ordinality as t(e, o) where greatest(p_pages, 1) <= (e->>0)::int order by o limit 1),
         jsonb_array_length((select valeur::jsonb from prive.reglages where cle = 'tarifs')) - 1)
$$;
create or replace function prive.duree_i(p_i int) returns int
language sql stable set search_path = public as $$
  select coalesce(((select valeur::jsonb from prive.reglages where cle = 'durees')->>p_i)::int,
                  (select valeur::int from prive.reglages where cle = 'validite_jours'), 30)
$$;

-- fin de validité : la durée du catalogue (sa formule) au lieu des 30 jours pour tous
create or replace function prive.cat_fin(c public.catalogues) returns timestamptz
language sql stable set search_path = public as $$
  select coalesce(c.paye_le, c.cree_le)
       + make_interval(days => coalesce(c.duree_jours, (select valeur::int from prive.reglages where cle = 'validite_jours'), 30)
                               + coalesce(c.prolonge_jours, 0))
$$;

-- la durée est fixée à la création et à chaque paiement (nouvelle formule payée = nouvelle durée à partir du paiement)
create or replace function prive.cat_duree_trg() returns trigger
language plpgsql set search_path = public as $$
declare a int;
begin
  if new.formule is not null and (tg_op = 'INSERT' or new.formule is distinct from old.formule or new.paye_le is distinct from old.paye_le) then
    a := ((select valeur::jsonb from prive.reglages where cle = 'tarifs')->(new.formule - 1)->>0)::int;
    if new.statut = 'paye' and a is not null then new.pages_ok := greatest(new.pages_ok, a); end if;
    new.duree_jours := prive.duree_i(new.formule - 1); new.duree_fixe := false;
  elsif new.test_formule is not null and (tg_op = 'INSERT' or new.test_formule is distinct from old.test_formule) then
    new.duree_jours := prive.duree_i(new.test_formule - 1);
  elsif not new.duree_fixe and (tg_op = 'INSERT' or new.paye_le is distinct from old.paye_le) then
    new.duree_jours := prive.duree_i(prive.tranche(greatest(new.pages_ok, new.pages, 1)));
  end if;
  return new;
end $$;
drop trigger if exists cat_duree on public.catalogues;
create trigger cat_duree before insert or update of paye_le, formule, test_formule on public.catalogues
  for each row execute function prive.cat_duree_trg();

-- « Ajouter un catalogue gratuit » : un bon gratuit non utilisé lève l'attente de 30 jours une fois
create or replace function prive.gratuit_bloque(p_compte uuid, p_id text)
returns timestamptz language sql stable set search_path = public as $$
  select case when exists (select 1 from prive.comptes_test t where t.compte = p_compte) then null
    when exists (select 1 from prive.cat_offres o where o.compte = p_compte and o.genre = 'gratuit'
                  and o.utilise_le is null and o.annule_le is null) then null
    else (select max(x.cree_le) + interval '30 days' from public.catalogues x
           where x.compte = p_compte and x.gratuit and x.id is distinct from p_id
             and x.cree_le > now() - interval '30 days') end
$$;
create or replace function prive.gratuit_bon_trg() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.gratuit and exists (select 1 from public.catalogues x where x.compte = new.compte and x.gratuit and x.id <> new.id
                               and x.cree_le > now() - interval '30 days')
     and not exists (select 1 from prive.comptes_test t where t.compte = new.compte) then
    update prive.cat_offres set utilise_le = now(), utilise_serie = new.serie
     where id = (select id from prive.cat_offres where compte = new.compte and genre = 'gratuit'
                  and utilise_le is null and annule_le is null order by le, id limit 1);
  end if;
  return null;
end $$;
drop trigger if exists cat_gratuit_bon on public.catalogues;
create trigger cat_gratuit_bon after insert on public.catalogues for each row execute function prive.gratuit_bon_trg();

-- montants offerts et réductions en % : déduits du prochain catalogue payant (les bons gratuits n'y touchent pas)
create or replace function prive.offre_appliquer(p_id text)
returns boolean language plpgsql security definer set search_path = public as $$
declare c public.catalogues; o prive.cat_offres; m int;
begin
  select * into c from public.catalogues where id = p_id for update;
  if not found or c.statut <> 'a_payer' or c.prix <= 0 or c.bloque then return false; end if;
  select * into o from prive.cat_offres where compte = c.compte and utilise_le is null and annule_le is null and genre <> 'gratuit'
    order by le, id limit 1 for update skip locked;
  if not found then return false; end if;
  m := case when o.genre = 'reduction' then least(c.prix, greatest(round(c.prix * o.pct / 100.0)::int, 0)) else least(o.montant, c.prix) end;
  update prive.cat_offres set utilise_le = now(), utilise_serie = c.serie,
    montant = case when o.genre = 'reduction' then m else montant end where id = o.id;
  if m >= c.prix then
    update public.catalogues set montant_paye = montant_paye + m, offert = offert + m, prix = 0, pages_ok = pages,
      statut = 'paye', paye_le = now(), paye_par = o.par, motif = 'Offert par VIGIE', maj_le = now() where id = c.id;
  else
    update public.catalogues set montant_paye = montant_paye + m, offert = offert + m, prix = prix - m,
      motif = case when o.genre = 'reduction' then 'Réduction VIGIE de ' || o.pct || ' % : ' || m || ' F en moins'
                   else 'VIGIE vous offre ' || m || ' F sur ce catalogue' end, maj_le = now() where id = c.id;
  end if;
  return true;
end $$;

create or replace function public.admin_reduction(p_compte uuid, p_pct int, p_motif text default null)
returns json language plpgsql security definer set search_path = public as $$
declare i bigint; b text;
begin
  perform public.admin_exiger(3);
  if p_pct is null or p_pct not between 5 and 100 then raise exception 'pct'; end if;
  if not exists (select 1 from prive.acces where compte = p_compte) then raise exception 'compte'; end if;
  insert into prive.cat_offres(compte, montant, motif, par, genre, pct)
    values (p_compte, 0, nullif(left(regexp_replace(trim(coalesce(p_motif, '')), '[\r\n<>]', ' ', 'g'), 120), ''), auth.uid(), 'reduction', p_pct)
    returning id into i;
  select boutique into b from public.comptes where id = p_compte;
  perform public.admin_noter('reduction_accordee', p_pct || ' % · ' || coalesce(b, p_compte::text));
  return json_build_object('id', i, 'pct', p_pct);
end $$;

create or replace function public.admin_gratuit_ajouter(p_compte uuid, p_motif text default null)
returns json language plpgsql security definer set search_path = public as $$
declare i bigint; b text;
begin
  perform public.admin_exiger(3);
  if not exists (select 1 from prive.acces where compte = p_compte) then raise exception 'compte'; end if;
  if exists (select 1 from prive.cat_offres where compte = p_compte and genre = 'gratuit' and utilise_le is null and annule_le is null) then
    raise exception 'gratuit_deja';
  end if;
  insert into prive.cat_offres(compte, montant, motif, par, genre)
    values (p_compte, 0, nullif(left(regexp_replace(trim(coalesce(p_motif, '')), '[\r\n<>]', ' ', 'g'), 120), ''), auth.uid(), 'gratuit')
    returning id into i;
  select boutique into b from public.comptes where id = p_compte;
  perform public.admin_noter('gratuit_ajoute', coalesce(b, p_compte::text));
  return json_build_object('id', i);
end $$;

-- changer la formule d'un catalogue : appliqué tout de suite, offert (0 F reçu) ou payé hors appli (montant reçu sur Wave)
create or replace function public.admin_catalogue_formule(p_serie text, p_formule int, p_recu int default 0, p_motif text default null)
returns json language plpgsql security definer set search_path = public as $$
declare c public.catalogues; t jsonb; a int; px int; r int := coalesce(p_recu, 0); garde boolean; d0 int;
begin
  perform public.admin_exiger(3);
  t := (select valeur::jsonb from prive.reglages where cle = 'tarifs');
  if p_formule is null or p_formule < 1 or p_formule > jsonb_array_length(t) then raise exception 'formule'; end if;
  a := (t->(p_formule - 1)->>0)::int; px := (t->(p_formule - 1)->>1)::int;
  if px <= 0 then raise exception 'formule'; end if;
  if r < 0 or r > px then raise exception 'montant'; end if;
  select * into c from public.catalogues where serie = upper(trim(p_serie)) for update;
  if not found then raise exception 'catalogue'; end if;
  if c.supprime_le is not null or c.pages_effacees_le is not null then raise exception 'supprime'; end if;
  if c.statut = 'declare' then raise exception 'paiement_en_attente'; end if;
  if c.gratuit then raise exception 'gratuit'; end if;
  if c.pages > a then raise exception 'formule_petite'; end if;
  p_motif := nullif(left(regexp_replace(trim(coalesce(p_motif, '')), '[\r\n<>]', ' ', 'g'), 120), '');
  -- payé et encore valable : la durée ne repart pas de zéro (même départ, fin jamais avancée) ; sinon elle part d'aujourd'hui
  garde := c.statut = 'paye' and c.paye_le is not null and prive.cat_fin(c) > now();
  d0 := c.duree_jours;
  update public.catalogues set formule = p_formule, statut = 'paye', prix = 0, wave_ref = null, test_formule = null,
    montant_paye = montant_paye + r, offert = offert + (px - r), paye_le = case when garde then c.paye_le else now() end, paye_par = auth.uid(),
    motif = coalesce(p_motif, case when r = 0 then 'Formule ' || p_formule || ' offerte par VIGIE' else 'Formule ' || p_formule || ' · ' || r || ' F reçus' end),
    maj_le = now() where id = c.id returning * into c;
  if garde and d0 is not null and c.duree_jours < d0 then
    update public.catalogues set duree_jours = d0 where id = c.id returning * into c;
  end if;
  perform public.admin_noter('formule_changee', c.serie || ' · formule ' || p_formule || ' · ' || r || ' F reçus · ' || coalesce(c.boutique, c.tel));
  return json_build_object('serie', c.serie, 'formule', p_formule, 'pages_ok', c.pages_ok, 'duree', c.duree_jours,
                           'fin', prive.cat_fin(c), 'validite', prive.cat_etat(c));
end $$;

-- durées réglables au back office (même ordre que les tarifs)
create or replace function public.admin_durees(p_durees jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare e jsonb;
begin
  perform public.admin_exiger(case when p_durees is null then 1 else 3 end);
  if p_durees is not null then
    if jsonb_typeof(p_durees) <> 'array' or jsonb_array_length(p_durees) not between 1 and 8 then raise exception 'durees'; end if;
    for e in select * from jsonb_array_elements(p_durees) loop
      if jsonb_typeof(e) <> 'number' or (e::text)::numeric <> floor((e::text)::numeric) or (e::text)::int not between 1 and 90 then raise exception 'durees'; end if;
    end loop;
    insert into prive.reglages values ('durees', p_durees::text) on conflict (cle) do update set valeur = excluded.valeur;
    perform public.admin_noter('durees', p_durees::text);
  end if;
  return (select valeur::jsonb from prive.reglages where cle = 'durees');
end $$;

drop function if exists public.admin_offres(uuid);
create function public.admin_offres(p_compte uuid)
returns table(id bigint, montant integer, motif text, le timestamptz, par text, utilise_serie text, utilise_le timestamptz,
              annule_le timestamptz, genre text, pct smallint)
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_exiger(1);
  return query select o.id, o.montant, o.motif, o.le, coalesce(m.nom, u.email::text), o.utilise_serie, o.utilise_le, o.annule_le, o.genre, o.pct
    from prive.cat_offres o left join public.admins m on m.id = o.par left join auth.users u on u.id = o.par
    where o.compte = p_compte order by o.le desc limit 50;
end $$;

-- l'appli reçoit les durées avec les tarifs, et la durée de chaque catalogue dans son état
create or replace function public.vg_catalogue_tarifs() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('tarifs', (select valeur::json from prive.reglages where cle = 'tarifs'),
                           'durees', (select valeur::json from prive.reglages where cle = 'durees'))
$$;
create or replace function prive.etat(c public.catalogues) returns json
language sql stable set search_path = public as $$
  select json_build_object('id', c.id, 'serie', c.serie, 'titre', c.titre, 'pages', c.pages, 'pages_ok', c.pages_ok,
    'prix', c.prix, 'statut', c.statut, 'motif', c.motif, 'wave_ref', c.wave_ref,
    'wave', case when c.statut in ('a_payer', 'declare', 'refuse') then (select valeur from prive.reglages where cle = 'wave_numero') end,
    'tarifs', (select valeur::json from prive.reglages where cle = 'tarifs'),
    'durees', (select valeur::json from prive.reglages where cle = 'durees'),
    'duree', coalesce(c.duree_jours, 30),
    'validite', prive.cat_etat(c), 'fin', prive.cat_fin(c), 'suppr', prive.cat_suppr(c),
    'gratuit', c.gratuit,
    'gratuit_dispo', prive.gratuit_bloque(c.compte, c.id) is null,
    'gratuit_libre', prive.gratuit_bloque(c.compte, null) is null,
    'gratuit_le', prive.gratuit_bloque(c.compte, null),
    'commandes', prive.cat_cmd_n(c),
    'commandes_m', (select coalesce(sum(m.montant),0) from prive.cat_commandes m where m.catalogue = c.id and m.quand < prive.cat_fin(c)),
    'commandes_l', (select coalesce(json_agg(json_build_object('quand', m.quand, 'nb', m.nb, 'montant', m.montant, 'articles', m.articles) order by m.quand desc), '[]'::json)
                    from (select * from prive.cat_commandes x where x.catalogue = c.id order by x.quand desc limit 20) m))
$$;

revoke all on function public.admin_reduction(uuid, int, text) from public, anon;
revoke all on function public.admin_gratuit_ajouter(uuid, text) from public, anon;
revoke all on function public.admin_catalogue_formule(text, int, int, text) from public, anon;
revoke all on function public.admin_durees(jsonb) from public, anon;
revoke all on function public.admin_offres(uuid) from public, anon;
grant execute on function public.admin_reduction(uuid, int, text) to authenticated;
grant execute on function public.admin_gratuit_ajouter(uuid, text) to authenticated;
grant execute on function public.admin_catalogue_formule(text, int, int, text) to authenticated;
grant execute on function public.admin_durees(jsonb) to authenticated;
grant execute on function public.admin_offres(uuid) to authenticated;
revoke all on function prive.cat_duree_trg() from public, anon, authenticated;
revoke all on function prive.gratuit_bon_trg() from public, anon, authenticated;

-- garantie VIGIE arrêtée (choix de Paul, 18 déc. 21 h 38) : plus aucun remboursement accordé ;
-- les crédits déjà accordés ne sont pas touchés (aucun au 18 déc. 21 h 40)
create or replace function public.admin_garantie_accorder(p_ref text)
returns json language plpgsql security definer set search_path to 'public' as $$
begin
  perform public.admin_exiger(3);
  raise exception 'garantie_fermee';
end $$;
revoke all on function public.admin_garantie_accorder(text) from public, anon;
grant execute on function public.admin_garantie_accorder(text) to authenticated;
