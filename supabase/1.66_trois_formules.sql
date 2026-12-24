set local check_function_bodies = off;
insert into prive.reglages(cle, valeur) values ('durees', '[30,30,30,30]'), ('validite_jours', '30'), ('verrou_jours', '7'), ('archive_jours', '30'), ('depart_max_jours', '30')
  on conflict (cle) do update set valeur = excluded.valeur;
alter table public.catalogues
  add column if not exists gratuit_pris_le timestamptz,            -- jour où ce catalogue a pris le gratuit de la boutique
  add column if not exists achat text,                             -- achat en cours : null (premier), 'difference', 'reouverture'
  add column if not exists prix_base integer,                      -- prix de l'achat en cours avant le bon
  add column if not exists remise integer not null default 0,      -- ce que le bon retire
  add column if not exists offre_id bigint,                        -- le bon posé sur l'achat en cours
  add column if not exists en_ligne_le timestamptz,                -- première mise en ligne (fichier vu chez Cloudinary)
  add column if not exists debut_le timestamptz,                   -- départ des 30 jours (null : pas encore parti)
  add column if not exists signe_le timestamptz,                   -- dernière autorisation d'envoi, tant que la mise en ligne n'est pas constatée
  add column if not exists acces_ferme_le timestamptz,             -- pages retirées d'internet (fermé, en pause, boutique inactive)
  add column if not exists acces_essai_le timestamptz;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'catalogues_achat_ck') then
    alter table public.catalogues add constraint catalogues_achat_ck check (achat in ('difference', 'reouverture'));
  end if; end $$;
update public.catalogues set gratuit_pris_le = cree_le where gratuit and gratuit_pris_le is null;
update public.catalogues set en_ligne_le = coalesce(paye_le, cree_le), debut_le = coalesce(paye_le, cree_le) where debut_le is null and (pages_ok > 0 or pages = 0);
alter table prive.cat_offres drop constraint if exists cat_offres_montant_check;
alter table prive.cat_offres drop constraint if exists cat_offres_genre;
alter table prive.cat_offres add constraint cat_offres_genre check (genre in ('montant', 'reduction', 'gratuit', 'premier'));
alter table prive.cat_offres add constraint cat_offres_montant_check
  check (montant between 0 and 100000 and (genre in ('reduction', 'gratuit') or montant >= 500));
create or replace function prive.prix_premier() returns integer language sql stable set search_path to 'public' as $$
  select (t->>1)::int from jsonb_array_elements((select valeur::jsonb from prive.reglages where cle = 'tarifs')) t
   where (t->>1)::int > 0 order by (t->>0)::int limit 1 $$;
create or replace function prive.prix_acquis(c public.catalogues) returns integer language sql stable set search_path to 'public' as $$
  select case when c.gratuit or c.statut = 'gratuit' or c.pages_ok <= 0 then 0
              else greatest(coalesce(prive.prix(c.pages_ok), (select max((t->>1)::int) from jsonb_array_elements((select valeur::jsonb from prive.reglages where cle = 'tarifs')) t)),
                            coalesce(prive.prix_premier(), 0)) end $$;
create table if not exists prive.gratuits_pris (
  id        bigserial primary key,
  catalogue text not null,
  serie     text,
  compte    uuid,
  tel_h     text,
  pris_le   timestamptz not null default now(),
  rendu_le  timestamptz,
  motif     text
);
create index if not exists gratuits_pris_compte on prive.gratuits_pris(compte);
create index if not exists gratuits_pris_tel on prive.gratuits_pris(tel_h);
create table if not exists prive.gratuits_cle (id int primary key default 1 check (id = 1), secret text not null);
insert into prive.gratuits_cle (id, secret) values (1, encode(extensions.gen_random_bytes(32), 'hex')) on conflict (id) do nothing;
revoke all on prive.gratuits_pris, prive.gratuits_cle from public, anon, authenticated;
create or replace function prive.tel_empreinte(t text) returns text language sql stable security definer set search_path to 'public' as $$
  select case when length(regexp_replace(coalesce(t, ''), '\D', '', 'g')) >= 8
    then encode(extensions.hmac(regexp_replace(t, '\D', '', 'g'), (select secret from prive.gratuits_cle where id = 1), 'sha256'), 'hex') end $$;
revoke all on function prive.tel_empreinte(text) from public;
insert into prive.gratuits_pris (catalogue, serie, compte, tel_h, pris_le)
  select c.id, c.serie, c.compte, prive.tel_empreinte(c.tel), c.gratuit_pris_le from public.catalogues c
   where c.gratuit_pris_le is not null and not exists (select 1 from prive.gratuits_pris g where g.catalogue = c.id);
create or replace function prive.gratuit_deja(p_compte uuid, p_id text) returns boolean language sql stable set search_path to 'public' as $$
  select exists (select 1 from prive.gratuits_pris g where g.rendu_le is null and g.catalogue is distinct from p_id
    and (g.compte = p_compte or g.tel_h = prive.tel_empreinte((select a.tel from prive.acces a where a.compte = p_compte)))) $$;
create or replace function prive.gratuit_bloque(p_compte uuid, p_id text) returns timestamptz language sql stable set search_path to 'public' as $$
  select case when exists (select 1 from prive.comptes_test t where t.compte = p_compte) then null
    when not prive.gratuit_deja(p_compte, p_id) then null
    when exists (select 1 from prive.cat_offres o where o.compte = p_compte and o.genre = 'gratuit'
                  and o.utilise_le is null and o.annule_le is null)
      then (select max(prive.cat_fin(x)) from public.catalogues x where x.compte = p_compte and x.gratuit and x.id is distinct from p_id
             and prive.cat_etat(x) = 'valable')
    else 'infinity'::timestamptz end $$;
create or replace function prive.gratuit_bon_trg() returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if tg_op = 'UPDATE' and new.gratuit_pris_le is not distinct from old.gratuit_pris_le then return null; end if;
  if new.gratuit_pris_le is null then
    if tg_op = 'UPDATE' then update prive.gratuits_pris set rendu_le = now(), motif = new.motif where catalogue = new.id and rendu_le is null; end if;
    return null;
  end if;
  if prive.gratuit_deja(new.compte, null) and not exists (select 1 from prive.comptes_test t where t.compte = new.compte) then
    update prive.cat_offres set utilise_le = now(), utilise_serie = new.serie
     where id = (select id from prive.cat_offres where compte = new.compte and genre = 'gratuit'
                  and utilise_le is null and annule_le is null order by le, id limit 1);
  end if;
  insert into prive.gratuits_pris (catalogue, serie, compte, tel_h, pris_le)
    values (new.id, new.serie, new.compte, prive.tel_empreinte(new.tel), new.gratuit_pris_le);
  return null;
end $$;
drop trigger if exists cat_gratuit_bon on public.catalogues;
create trigger cat_gratuit_bon after insert or update of gratuit_pris_le on public.catalogues for each row execute function prive.gratuit_bon_trg();
create or replace function prive.cat_depart_max(c public.catalogues) returns timestamptz language sql stable set search_path to 'public' as $$
  select coalesce(c.paye_le, c.gratuit_pris_le, c.cree_le)
       + make_interval(days => coalesce((select valeur::int from prive.reglages where cle = 'depart_max_jours'), 30)) $$;
create or replace function prive.cat_debut(c public.catalogues) returns timestamptz language sql stable set search_path to 'public' as $$
  select case when c.debut_le is not null then c.debut_le
              when c.pages_ok > 0 then least(now(), prive.cat_depart_max(c))
              else coalesce(c.paye_le, c.cree_le) end $$;
create or replace function prive.cat_fin(c public.catalogues) returns timestamptz language sql stable set search_path to 'public' as $$
  select prive.cat_debut(c)
       + make_interval(days => coalesce(c.duree_jours, (select valeur::int from prive.reglages where cle = 'validite_jours'), 30)
                               + coalesce(c.prolonge_jours, 0)) $$;
create or replace function prive.cat_debut_trg() returns trigger language plpgsql set search_path to 'public' as $$
begin
  if new.paye_le is distinct from old.paye_le and new.debut_le is not distinct from old.debut_le then
    new.debut_le := case when new.en_ligne_le is not null then coalesce(new.paye_le, old.debut_le) end;
  end if;
  return new;
end $$;
drop trigger if exists cat_debut on public.catalogues;
create trigger cat_debut before update of paye_le on public.catalogues for each row execute function prive.cat_debut_trg();
create or replace function prive.cat_limite(c public.catalogues) returns timestamptz language sql stable set search_path to 'public' as $$
  select prive.cat_fin(c) + make_interval(days => coalesce((select valeur::int from prive.reglages where cle = 'verrou_jours'), 7)) $$;
create or replace function prive.cat_suppr(c public.catalogues) returns timestamptz language sql stable set search_path to 'public' as $$
  select prive.cat_limite(c) + make_interval(days => coalesce((select valeur::int from prive.reglages where cle = 'archive_jours'), 30)) $$;
create or replace function prive.cat_etat(c public.catalogues) returns text language sql stable set search_path to 'public' as $$
  select case
    when c.supprime_le is not null then 'supprime'
    when now() < prive.cat_fin(c) then 'valable'
    when now() < prive.cat_limite(c) or c.statut = 'declare' then 'verrouille'
    when now() < prive.cat_suppr(c) then 'archive'
    else 'supprime' end $$;
create or replace function prive.cat_attend(c public.catalogues) returns boolean language sql stable set search_path to 'public' as $$
  select c.debut_le is null and c.pages_ok > 0 and now() < prive.cat_depart_max(c) $$;
create or replace function prive.cat_lancer(p_id text, p_quand timestamptz) returns void language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues; d timestamptz;
begin
  select * into c from public.catalogues where id = p_id for update;
  if not found or c.pages_ok <= 0 or c.debut_le is not null then return; end if;
  d := least(greatest(coalesce(p_quand, now()), coalesce(c.paye_le, c.gratuit_pris_le, c.cree_le)), now(), prive.cat_depart_max(c));
  update public.catalogues set debut_le = d, maj_le = now() where id = c.id;
  if not c.gratuit then
    update public.catalogues x set debut_le = d, maj_le = now()
     where x.compte = c.compte and x.id <> c.id and x.debut_le is null and x.pages_ok > 0 and not x.gratuit and x.supprime_le is null
       and (x.serie = c.couvert_par or x.couvert_par = c.serie or x.couvert_par = c.couvert_par);
  end if;
end $$;
create or replace function public.vg_catalogue_en_ligne(p_id text, p_quand timestamptz default null) returns json
 language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues;
begin
  select * into c from public.catalogues where id = p_id for update;
  if not found or c.supprime_le is not null then return json_build_object('err', 'identifiant'); end if;
  update public.catalogues set en_ligne_le = coalesce(en_ligne_le, least(greatest(coalesce(p_quand, now()), cree_le), now())), signe_le = null, maj_le = now() where id = p_id;
  perform prive.cat_lancer(p_id, p_quand);
  select * into c from public.catalogues where id = p_id;
  return prive.etat(c);
end $$;
create or replace function public.vg_catalogue_signe(p_id text) returns void language sql security definer set search_path to 'public' as $$
  update public.catalogues set signe_le = now(), acces_essai_le = null where id = p_id and debut_le is null and pages_ok > 0 $$;
create or replace function public.vg_catalogue_pas_en_ligne(p_id text) returns void language sql security definer set search_path to 'public' as $$
  update public.catalogues set signe_le = null where id = p_id and signe_le < now() - interval '70 minutes' $$;
create or replace function prive.cat_visible(c public.catalogues) returns boolean language sql stable set search_path to 'public' as $$
  select prive.cat_etat(c) = 'valable' and not c.bloque and prive.statut_de(c.compte) <> 'inactif' $$;
create or replace function prive.acces_a_faire() returns table(id text, quoi text) language sql stable set search_path to 'public' as $$
  select c.id, case when c.signe_le is not null and c.debut_le is null then 'constater' when prive.cat_visible(c) then 'ouvrir' else 'fermer' end
    from public.catalogues c
   where c.supprime_le is null and c.pages_effacees_le is null and prive.cat_etat(c) <> 'supprime'
     and coalesce(c.acces_essai_le, '-infinity') < now() - interval '3 minutes'
     and ((c.signe_le < now() - interval '3 minutes' and c.debut_le is null)
       or (c.en_ligne_le is not null and prive.cat_visible(c) = (c.acces_ferme_le is not null)))
   order by coalesce(c.acces_essai_le, '-infinity'), c.id $$;
create or replace function public.vg_acces_lot(p_n integer default 5) returns table(id text, quoi text) language plpgsql security definer set search_path to 'public' as $$
begin
  return query with l as (select a.id, a.quoi from prive.acces_a_faire() a limit least(greatest(coalesce(p_n, 5), 1), 20)),
    m as (update public.catalogues c set acces_essai_le = now() from l where c.id = l.id returning c.id)
    select l.id, l.quoi from l join m on m.id = l.id;
end $$;
create or replace function public.vg_acces_ferme(p_id text) returns boolean language sql stable security definer set search_path to 'public' as $$
  select coalesce((select c.acces_ferme_le is not null from public.catalogues c where c.id = p_id), false) $$;
create or replace function public.vg_acces_fait(p_id text, p_ferme boolean) returns void language sql security definer set search_path to 'public' as $$
  update public.catalogues set acces_ferme_le = case when p_ferme then coalesce(acces_ferme_le, now()) end, acces_essai_le = null where id = p_id $$;
create or replace function prive.cat_boutique(c public.catalogues) returns boolean language sql stable set search_path to 'public' as $$ select false $$;
create or replace function prive.offre_rendre(p_id text) returns void language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues;
begin
  select * into c from public.catalogues where id = p_id for update;
  if not found or c.offre_id is null then return; end if;
  update prive.cat_offres set utilise_le = null, utilise_serie = null, montant = case when genre = 'reduction' then 0 else montant end
   where id = c.offre_id and annule_le is null;
  update public.catalogues set offre_id = null, remise = 0,
    prix = case when statut in ('a_payer', 'refuse') then coalesce(prix_base, prix) else prix end where id = p_id;
end $$;
create or replace function prive.deja_achete(p_compte uuid) returns boolean language sql stable set search_path to 'public' as $$
  select exists (select 1 from public.catalogues x where x.compte = p_compte and x.montant_paye > x.offert)
      or exists (select 1 from prive.paiements p where p.compte = p_compte) $$;
create or replace function prive.offre_appliquer(p_id text) returns boolean language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues; o prive.cat_offres; m int;
begin
  select * into c from public.catalogues where id = p_id for update;
  if not found or c.statut <> 'a_payer' or c.prix <= 0 or c.bloque or c.offre_id is not null then return false; end if;
  select * into o from prive.cat_offres f where f.compte = c.compte and f.utilise_le is null and f.annule_le is null and f.genre <> 'gratuit'
      and (f.genre <> 'premier' or (c.achat is distinct from 'difference' and c.prix = prive.prix_premier() and c.prix > f.montant
                                    and not prive.deja_achete(c.compte)))
    order by (f.genre = 'premier') desc, f.le, f.id limit 1 for update skip locked;
  if not found then return false; end if;
  m := case o.genre when 'reduction' then least(c.prix, greatest(round(c.prix * o.pct / 100.0)::int, 0))
                    when 'premier' then c.prix - o.montant else least(o.montant, c.prix) end;
  update prive.cat_offres set utilise_le = now(), utilise_serie = c.serie,
    montant = case when o.genre = 'reduction' then m else montant end where id = o.id;
  update public.catalogues set prix_base = c.prix, remise = m, offre_id = o.id, prix = c.prix - m,
    motif = case o.genre when 'reduction' then 'Réduction VIGIE de ' || o.pct || ' % : ' || m || ' F en moins'
                         when 'premier' then 'Bon VIGIE : premier mois à ' || o.montant || ' F au lieu de ' || c.prix || ' F'
                         else 'VIGIE vous offre ' || m || ' F sur ce catalogue' end, maj_le = now() where id = c.id;
  if m >= c.prix then perform prive.acheter_fin(c.id, o.par, 'Offert par VIGIE'); end if;
  return true;
end $$;
create or replace function prive.acheter(p_id text, p_base int, p_achat text, p_pages int, p_titre text) returns void
 language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues;
begin
  select * into c from public.catalogues where id = p_id for update;
  if p_achat is distinct from 'difference' and c.mois = 3 then p_base := prive.prix_duree(p_base, 3); end if;
  if c.statut in ('a_payer', 'refuse') and c.prix_base = p_base and c.achat is not distinct from p_achat then
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, maj_le = now() where id = p_id;
    return;
  end if;
  perform prive.offre_rendre(p_id);
  update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, statut = 'a_payer', prix = p_base, prix_base = p_base,
    achat = p_achat, mois = case when p_achat = 'difference' then 1 else mois end, wave_ref = null, declare_le = null,
    motif = case p_achat when 'difference' then 'Différence pour passer à la formule ' || prive.formule_nom(prive.prix(p_pages))
                         when 'reouverture' then 'Réouverture avec le même lien' when 'renouvellement' then 'Renouvellement, jours restants gardés' end,
    maj_le = now() where id = p_id;
end $$;
create or replace function prive.acheter_fin(p_id text, p_par uuid, p_motif text) returns public.catalogues
 language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues; o public.catalogues; diff boolean; plus int := 0; garde boolean; f timestamptz; d timestamptz; x record;
begin
  select * into o from public.catalogues where id = p_id for update;
  diff := o.achat is not distinct from 'difference';
  f := prive.cat_fin(o);
  if diff and f <= now() and o.declare_le is not null then
    plus := greatest(1, ceil(extract(epoch from now() - o.declare_le) / 86400.0)::int); end if;
  garde := not diff and o.en_ligne_le is not null and o.debut_le is not null and o.pages_ok > 0
     and (o.achat is not distinct from 'renouvellement' or (o.gratuit and f > now() and coalesce(o.declare_le, now()) >= prive.renouveler_le(o)));
  update public.catalogues set montant_paye = montant_paye + prix + remise, offert = offert + remise, prix = 0,
    pages_ok = case when o.achat is not distinct from 'renouvellement' then greatest(pages, 1) else pages end, statut = 'paye',
    paye_le = case when diff then paye_le else now() end, paye_par = p_par,
    prolonge_jours = case when diff then prolonge_jours + plus when achat in ('reouverture', 'renouvellement') or gratuit then 0 else prolonge_jours end,
    couvert_par = case when o.achat is not distinct from 'renouvellement' or diff then couvert_par end, gratuit = false, formule = null, test_formule = null,
    achat = null, mois = 1, prix_base = null, remise = 0, offre_id = null, motif = p_motif, maj_le = now() where id = p_id;
  if not diff then
    if o.mois = 3 then
      update public.catalogues set duree_jours = 90 where id = p_id;
      update public.catalogues set duree_jours = 90 where compte = o.compte and couvert_par = o.serie and id <> p_id and supprime_le is null and paye_le = now();
    end if;
    if garde then
      d := greatest(f, now());
      update public.catalogues set debut_le = d where id = p_id;
      if not o.gratuit then
        for x in select g.id from public.catalogues g where g.compte = o.compte and g.id <> o.id and not g.gratuit and g.supprime_le is null and g.statut = 'paye' and not g.bloque
                   and prive.cat_etat(g) in ('valable', 'verrouille') and g.debut_le is not null and coalesce(g.couvert_par, g.serie) = coalesce(o.couvert_par, o.serie)
                 order by prive.cat_fin(g) desc limit greatest(prive.limite_actifs(prive.prix_acquis(o)) - 1, 0) loop
          update public.catalogues set paye_le = now(), debut_le = d, prolonge_jours = 0, maj_le = now() where id = x.id;
          update public.catalogues set duree_jours = case when o.mois = 3 then 90 else 30 end where id = x.id;
        end loop;
      end if;
    end if;
  end if;
  select * into c from public.catalogues where id = p_id;   -- relu : un catalogue couvert déjà en ligne a pu faire partir les jours
  return c;
end $$;
create or replace function prive.paiement_trace() returns trigger language plpgsql security definer set search_path to 'public' as $$
declare d int := (coalesce(new.montant_paye, 0) - coalesce(new.offert, 0)) - (coalesce(old.montant_paye, 0) - coalesce(old.offert, 0));
begin
  if d <= 0 then return new; end if;
  insert into prive.paiements (catalogue, serie, compte, boutique, tel, montant, pages, formule, genre, wave_txn, payeur,
                               declare_le, par, par_nom, par_role, mois, achat)
  select new.id, new.serie, new.compte, new.boutique, new.tel, d, coalesce(new.pages_ok, new.pages),
         coalesce(new.formule, greatest(prive.formule_de(coalesce(new.pages_ok, new.pages)), 2::smallint)),
         case when old.statut in ('declare', 'a_payer') then 'wave' else 'formule' end,
         nullif(current_setting('vigie.paie_txn', true), ''), nullif(current_setting('vigie.paie_payeur', true), ''),
         old.declare_le, auth.uid(), coalesce(a.nom, u.email::text, 'Automatique'), a.role,
         case when old.statut in ('declare', 'a_payer') then old.mois else 1 end, case when old.statut in ('declare', 'a_payer') then old.achat end
    from (select 1) x left join public.admins a on a.id = auth.uid() left join auth.users u on u.id = auth.uid();
  return new;
end $$;
create or replace function prive.couverture(p_compte uuid, p_id text, p_prix integer) returns public.catalogues language sql stable set search_path to 'public' as $$
  select x.* from public.catalogues x
   where x.compte = p_compte and x.id is distinct from p_id and coalesce(p_prix, 0) > 0
     and (x.statut = 'paye' or (x.achat is not distinct from 'renouvellement' and x.statut in ('a_payer', 'declare', 'refuse'))) and not x.gratuit and not x.bloque and x.test_formule is null
     and x.supprime_le is null and x.pages_effacees_le is null and x.pages_ok > 0
     and prive.cat_etat(x) = 'valable'
     and prive.groupe_n(x, p_id) < prive.limite_actifs(p_prix)
     and case when (select valeur from prive.reglages where cle = 'couverture') = 'inferieure'
              then prive.prix_acquis(x) >= p_prix else prive.prix_acquis(x) = p_prix end
   order by prive.cat_fin(x) desc, (x.couvert_par is null) desc, x.cree_le limit 1 $$;
create or replace function prive.couvrir(p_id text, p_cov text) returns void language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues; v public.catalogues; garde boolean;
begin
  perform prive.offre_rendre(p_id);
  select * into c from public.catalogues where id = p_id for update;
  select * into v from public.catalogues where id = p_cov;
  if c.id is null or v.id is null then return; end if;
  garde := prive.prix_acquis(c) > 0 and c.paye_le is not null and prive.cat_etat(c) = 'valable' and prive.cat_fin(c) >= prive.cat_fin(v);
  update public.catalogues set statut = 'paye', prix = 0, wave_ref = null, gratuit = false, formule = null, test_formule = null,
    pages_ok = case when prive.cat_etat(c) = 'valable' and not c.gratuit then greatest(pages_ok, pages) else pages end,
    paye_le = case when garde then c.paye_le else v.paye_le end, couvert_par = v.serie,
    achat = null, prix_base = null, remise = 0, offre_id = null,
    motif = 'Formule déjà payée avec ' || v.serie || case when prive.cat_attend(v) and c.en_ligne_le is null then ', 30 jours à partir de la mise en ligne'
                 else ', valable jusqu''au ' || to_char(prive.cat_fin(v) at time zone 'Africa/Abidjan', 'DD/MM/YYYY') end,
    maj_le = now() where id = p_id;
  if not garde then
    update public.catalogues set duree_jours = v.duree_jours, prolonge_jours = coalesce(v.prolonge_jours, 0), debut_le = v.debut_le where id = p_id;
    if v.debut_le is null and c.en_ligne_le is not null then perform prive.cat_lancer(p_id, now()); end if;
  end if;
end $$;
create or replace function prive.couvrir_trg() returns trigger language plpgsql security definer set search_path to 'public' as $$
declare x record;
begin
  if pg_trigger_depth() > 1 or new.statut <> 'paye' or old.statut = 'paye' or new.gratuit or new.test_formule is not null then return null; end if;
  for x in select c.id, c.pages from public.catalogues c
            where c.compte = new.compte and c.id <> new.id and c.statut in ('a_payer', 'refuse') and c.prix > 0
              and not c.bloque and c.supprime_le is null and prive.cat_etat(c) in ('valable', 'verrouille')
            order by (c.pages_ok > 0) desc, c.cree_le, c.id loop
    if (prive.couverture(new.compte, x.id, greatest(prive.prix(x.pages), prive.prix_premier()))).id is not distinct from new.id
      then perform prive.couvrir(x.id, new.id); end if;
  end loop;
  return null;
end $$;
create or replace function prive.etat(c public.catalogues) returns json language sql stable set search_path to 'public' as $$
  select json_build_object('id', c.id, 'serie', c.serie, 'titre', c.titre, 'pages', c.pages,
    'pages_ok', case when c.statut in ('a_payer', 'declare', 'refuse') and prive.cat_etat(c) <> 'valable' then 0 else c.pages_ok end,
    'prix', c.prix, 'statut', c.statut, 'motif', c.motif, 'wave_ref', c.wave_ref,
    'achat', c.achat, 'base', c.prix_base, 'remise', c.remise,
    'bon', (select o.genre from prive.cat_offres o where o.id = c.offre_id),
    'acquis', prive.prix_acquis(c),
    'wave', case when c.statut in ('a_payer', 'declare', 'refuse') then (select valeur from prive.reglages where cle = 'wave_numero') end,
    'tarifs', (select valeur::json from prive.reglages where cle = 'tarifs'),
    'durees', (select valeur::json from prive.reglages where cle = 'durees'),
    'duree', coalesce(c.duree_jours, 30),
    'validite', prive.cat_etat(c), 'fin', prive.cat_fin(c), 'limite', prive.cat_limite(c), 'suppr', prive.cat_suppr(c),
    'attend', prive.cat_attend(c), 'depart_max', case when prive.cat_attend(c) then prive.cat_depart_max(c) end,
    'gratuit', c.gratuit, 'mois', c.mois, 'packs', prive.packs_json(), 'articles', c.articles,
    'pack', case when c.statut in ('a_payer', 'refuse') and c.achat is distinct from 'difference' then prive.prix_duree(prive.prix_mois_seul(c), 3) end,
    'mensuel', case when c.statut in ('a_payer', 'refuse') and c.achat is distinct from 'difference' then prive.prix_mois_seul(c) end,
    'renouveler', prive.renouvelable(c), 'renouveler_le', prive.renouveler_le(c),
    'reste_mois', case when prive.prix_acquis(c) > 0 and prive.cat_etat(c) = 'valable' then prive.mois_restants(c) end,
    'bilan', prive.bilan(c), 'stats', prive.stats(c),
    'gratuit_dispo', prive.gratuit_bloque(c.compte, c.id) is null,
    'gratuit_libre', prive.gratuit_bloque(c.compte, null) is null,
    'gratuit_le', nullif(prive.gratuit_bloque(c.compte, null), 'infinity'), 'bloque', c.bloque,
    'commandes', prive.cat_cmd_n(c),
    'commandes_m', (select coalesce(sum(m.montant),0) from prive.cat_commandes m where m.catalogue = c.id and m.quand < prive.cat_fin(c)),
    'commandes_l', (select coalesce(json_agg(json_build_object('quand', m.quand, 'nb', m.nb, 'montant', m.montant, 'articles', m.articles) order by m.quand desc), '[]'::json)
                    from (select * from prive.cat_commandes x where x.catalogue = c.id order by x.quand desc limit 20) m)) $$;
create or replace function public.vg_catalogue_devis(p_compte uuid, p_id text, p_pages integer, p_titre text) returns json
 language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues; v public.catalogues; e text; pr int; a int; t text; b text;
begin
  if p_id is null or p_id !~ '^[a-z0-9]{12}$' or p_pages is null or p_pages < 1 then return json_build_object('err', 'donnees'); end if;
  perform pg_advisory_xact_lock(hashtext('vigie_gratuit_' || p_compte::text));
  if prive.prix(p_pages) is null then return json_build_object('err', 'pages'); end if;
  p_titre := nullif(left(regexp_replace(trim(coalesce(p_titre, '')), '[\r\n<>]', ' ', 'g'), 40), '');
  select * into c from public.catalogues where id = p_id for update;
  if found and c.compte <> p_compte then return json_build_object('err', 'identifiant'); end if;

  if not found then
    select tel into t from prive.acces where compte = p_compte;
    if t is null then return json_build_object('err', 'compte'); end if;
    if (select count(*) from public.catalogues where compte = p_compte and cree_le > now() - interval '1 day')
       >= coalesce((select valeur::int from prive.reglages where cle = 'catalogues_par_jour'), 30) then
      return json_build_object('err', 'limite');
    end if;
    select boutique into b from public.comptes where id = p_compte;
    pr := prive.prix_compte(p_compte, p_id, p_pages);
    if prive.actifs_bloque(p_compte, p_id, pr) then return json_build_object('err', 'actifs', 'n', prive.actifs_n(p_compte, p_id), 'max', prive.actifs_max(p_compte, p_id, pr)); end if;
    insert into public.catalogues(id, compte, tel, boutique, titre, pages, prix, prix_base, statut, pages_ok, gratuit, gratuit_pris_le)
      values (p_id, p_compte, t, left(b, 80), p_titre, p_pages, pr, nullif(pr, 0), case when pr = 0 then 'gratuit' else 'a_payer' end,
              case when pr = 0 then p_pages else 0 end, pr = 0, case when pr = 0 then now() end);
    v := prive.couverture(p_compte, p_id, pr);
    if pr > 0 and v.id is not null then perform prive.couvrir(p_id, v.id); end if;
    select * into c from public.catalogues where id = p_id;
    return prive.etat(c);
  end if;

  if c.bloque then return json_build_object('err', 'bloque'); end if;
  e := prive.cat_etat(c);
  if e = 'supprime' then return json_build_object('err', 'expire', 'etat', prive.etat(c)); end if;
  if e = 'archive' then return json_build_object('err', 'archive', 'etat', prive.etat(c)); end if;   -- seul le chef d'agence rouvre
  if c.statut = 'declare' then
    if p_pages > c.pages then return json_build_object('err', 'en_attente', 'etat', prive.etat(c)); end if;
    update public.catalogues set titre = coalesce(p_titre, titre), maj_le = now() where id = p_id returning * into c;
    return prive.etat(c);
  end if;

  a := prive.prix_acquis(c);
  if e = 'verrouille' then p_pages := greatest(p_pages, case when c.articles is not null then ceil(c.articles / 4.0)::int else least(c.pages, c.pages_ok) end); end if;
  if e = 'verrouille' then pr := prive.prix_compte(p_compte, null, p_pages);
  elsif c.gratuit then pr := prive.prix(p_pages);
  elsif a > 0 then pr := greatest(prive.prix(p_pages), prive.prix_premier());
  else pr := prive.prix_compte(p_compte, p_id, p_pages); end if;

  if (e = 'verrouille' or c.pages_ok = 0) and prive.actifs_bloque(p_compte, p_id, pr) then
    return json_build_object('err', 'actifs', 'n', prive.actifs_n(p_compte, p_id), 'max', prive.actifs_max(p_compte, p_id, pr), 'etat', prive.etat(c)); end if;

  if e = 'valable' and c.achat is not distinct from 'renouvellement' and ((c.gratuit and pr = 0) or (a > 0 and pr <= a)) and prive.prix(p_pages) = prive.prix(c.pages) then
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, pages_ok = greatest(pages_ok, p_pages), maj_le = now() where id = p_id returning * into c;
    return prive.etat(c);
  end if;
  if e = 'valable' and ((c.gratuit and pr = 0) or (a > 0 and pr <= a)) then
    perform prive.offre_rendre(p_id);
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, pages_ok = greatest(pages_ok, p_pages), prix = 0,
      statut = case when c.gratuit then 'gratuit' else 'paye' end, achat = null, mois = 1, prix_base = null, wave_ref = case when c.statut = 'paye' then wave_ref end,
      motif = case when c.statut = 'paye' or test_formule is not null then motif end, maj_le = now() where id = p_id returning * into c;
    return prive.etat(c);
  end if;

  if pr = 0 then   -- prend le gratuit (jamais débloqué, ou fermé et gratuit de nouveau disponible) : 30 jours à partir d'aujourd'hui
    perform prive.offre_rendre(p_id);
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, pages_ok = p_pages, prix = 0, statut = 'gratuit', gratuit = true,
      gratuit_pris_le = now(), paye_le = case when e = 'verrouille' then now() else paye_le end,
      prolonge_jours = case when e = 'verrouille' then 0 else prolonge_jours end, formule = null, test_formule = null, couvert_par = null,
      achat = null, prix_base = null, wave_ref = null, motif = null, maj_le = now() where id = p_id returning * into c;
    return prive.etat(c);
  end if;

  v := prive.couverture(p_compte, p_id, pr);
  if v.id is not null then
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages where id = p_id;
    perform prive.couvrir(p_id, v.id);
  elsif e = 'verrouille' then perform prive.acheter(p_id, pr, case when c.pages_ok > 0 then 'reouverture' end, p_pages, p_titre);
  elsif a > 0 then perform prive.acheter(p_id, prive.prix_duree(pr, prive.mois_restants(c)) - prive.prix_duree(a, prive.mois_restants(c)), 'difference', p_pages, p_titre);
  else perform prive.acheter(p_id, pr, null, p_pages, p_titre); end if;
  select * into c from public.catalogues where id = p_id;
  return prive.etat(c);
end $$;
create or replace function public.vg_catalogue_declarer(p_compte uuid, p_id text, p_ref text) returns json
 language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues;
        v_ref text := nullif(left(regexp_replace(upper(coalesce(p_ref, '')), '[^A-Z0-9.-]', '', 'g'), 30), '');
begin
  select * into c from public.catalogues where id = p_id and compte = p_compte for update;
  if not found then return json_build_object('err', 'identifiant'); end if;
  if c.statut not in ('a_payer', 'refuse') then return prive.etat(c); end if;
  if prive.cat_etat(c) = 'archive' then return json_build_object('err', 'archive', 'etat', prive.etat(c)); end if;
  if prive.cat_etat(c) = 'supprime' or (c.achat = 'difference' and prive.cat_etat(c) <> 'valable') then
    return json_build_object('err', 'expire', 'etat', prive.etat(c)); end if;
  if (prive.cat_etat(c) <> 'valable' or c.pages_ok = 0) and prive.actifs_bloque(p_compte, p_id, prive.prix(c.pages)) then
    return json_build_object('err', 'actifs', 'n', prive.actifs_n(p_compte, p_id), 'max', prive.actifs_max(p_compte, p_id, prive.prix(c.pages)), 'etat', prive.etat(c)); end if;
  if (select count(*) from public.catalogues where compte = p_compte and statut = 'declare') >= 10 then
    return json_build_object('err', 'limite');
  end if;
  if v_ref is not null and exists (select 1 from public.catalogues
       where regexp_replace(wave_ref, '[^A-Z0-9]', '', 'g') = regexp_replace(v_ref, '[^A-Z0-9]', '', 'g')
         and id <> p_id and statut in ('declare', 'paye')) then
    return json_build_object('err', 'ref_utilisee');
  end if;
  update public.catalogues set statut = 'declare', declare_le = now(), maj_le = now(), wave_ref = v_ref,
    motif = case when c.statut = 'refuse' then null else motif end where id = p_id returning * into c;
  return prive.etat(c);
end $$;
create or replace function public.vg_catalogue_signable(p_compte uuid, p_id text, p_total integer) returns boolean
 language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from public.catalogues c where c.id = p_id and c.compte = p_compte and not c.bloque
                  and (c.pages_ok > 0 or c.pages = 0) and c.pages <= c.pages_ok
                  and p_total between 1 and prive.pages_max(c) + case when c.gratuit or c.statut = 'gratuit' then 5 else 4 end
                  and prive.cat_etat(c) = 'valable') $$;
drop function if exists public.catalogue_info(text);
create function public.catalogue_info(p_id text)
 returns table(tel text, boutique text, bloque boolean, verifie boolean, serie text, pages_max integer, validite text, fin timestamptz, suppr timestamptz, boutique_ok boolean, rdv boolean, limite timestamptz, prix1 integer)
 language sql stable security definer set search_path to 'public' as $$
  select c.tel, c.boutique, c.bloque or prive.statut_de(c.compte) = 'inactif', coalesce(a.tel_verifie and a.tel = c.tel, false),
         c.serie, c.pages_ok * 4 + case when c.gratuit or c.statut = 'gratuit' then 5 else 4 end, prive.cat_etat(c), prive.cat_fin(c), prive.cat_suppr(c),
         prive.cat_boutique(c) and prive.statut_de(c.compte) <> 'inactif',
         prive.rdv_boutique(c.id) is not null, prive.cat_limite(c), prive.prix_premier()
  from public.catalogues c left join prive.acces a on a.compte = c.compte
  where c.id = p_id and p_id ~ '^[a-z0-9]{12}$' $$;
revoke all on function public.catalogue_info(text) from public;
grant execute on function public.catalogue_info(text) to anon, authenticated;
create or replace function public.vg_gratuit_info(p_compte uuid) returns json language sql stable security definer set search_path to 'public' as $$
  select json_build_object('actifs', prive.actifs_n(p_compte, null), 'actifs_max', prive.actifs_max(p_compte, null, 0), 'dispo', b.le is null, 'le', nullif(b.le, 'infinity'),
    'serie', case when b.le is not null then (select x.serie from public.catalogues x
       where x.compte = p_compte and x.gratuit_pris_le is not null order by x.gratuit_pris_le desc limit 1) end,
    'test', exists (select 1 from prive.comptes_test t where t.compte = p_compte),
    'bon', case when not prive.deja_achete(p_compte) then (select o.montant from prive.cat_offres o where o.compte = p_compte and o.genre = 'premier'
       and o.utilise_le is null and o.annule_le is null order by o.le limit 1) end)
  from (select prive.gratuit_bloque(p_compte, null) as le) b $$;
create or replace function prive.statut_appliquer(p_compte uuid, p_ancien text, p_nouveau text) returns void
 language plpgsql security definer set search_path to 'public', 'prive' as $$
declare tar jsonb; gmax int;
begin
  if p_nouveau = 'testeur' then
    insert into prive.comptes_test(compte) values (p_compte) on conflict do nothing;
  elsif p_ancien = 'testeur' then
    delete from prive.comptes_test where compte = p_compte;
    select valeur::jsonb into tar from prive.reglages where cle = 'tarifs';
    gmax := coalesce((select (e ->> 0)::int from jsonb_array_elements(tar) e where (e ->> 1)::int = 0
                      order by (e ->> 0)::int desc limit 1), 0);
    update public.catalogues set test_formule = null, wave_ref = null,
      motif = 'Fin du statut Testeur',
      pages_ok = case when pages <= gmax then pages else 0 end, paye_le = null,
      prix = case when pages <= gmax then 0 else coalesce(prive.prix(pages), 0) end,
      prix_base = case when pages <= gmax then null else prive.prix(pages) end, achat = null,
      statut = case when pages <= gmax then 'gratuit' else 'a_payer' end,
      gratuit = pages <= gmax, gratuit_pris_le = case when pages <= gmax then coalesce(gratuit_pris_le, cree_le) else gratuit_pris_le end,
      maj_le = now()
     where compte = p_compte and test_formule is not null and coalesce(montant_paye, 0) = 0;
  end if;
  if p_nouveau = 'inactif' then
    begin
      execute 'delete from auth.sessions where user_id = $1' using p_compte;
    exception when undefined_table or insufficient_privilege then null;
    end;
  end if;
end $$;
create or replace function public.vg_test_formule(p_compte uuid, p_id text, p_mdp text, p_formule integer) returns json
 language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare t prive.comptes_test; c public.catalogues; tar jsonb; n int; k0 int; bas int; haut int; px int; ferme boolean;
begin
  select * into t from prive.comptes_test where compte = p_compte for update;
  if not found then return json_build_object('err', 'pas_test'); end if;
  if t.bloque_jusqu > now() then return json_build_object('err', 'bloque', 'jusqu', t.bloque_jusqu); end if;
  if t.mdp is null then return json_build_object('err', 'sans_mdp'); end if;
  if p_mdp is null or extensions.crypt(p_mdp, t.mdp) <> t.mdp then
    update prive.comptes_test set echecs = echecs + 1,
      bloque_jusqu = case when echecs + 1 >= 5 then now() + interval '15 minutes' end where compte = p_compte;
    return json_build_object('err', 'mdp', 'reste', greatest(0, 4 - t.echecs));
  end if;
  update prive.comptes_test set echecs = 0, bloque_jusqu = null where compte = p_compte;
  if p_id is null or p_id !~ '^[a-z0-9]{12}$' then return json_build_object('err', 'donnees'); end if;
  select * into c from public.catalogues where id = p_id and compte = p_compte for update;
  if not found then return json_build_object('err', 'catalogue'); end if;
  if c.bloque then return json_build_object('err', 'bloque_cat'); end if;
  if prive.cat_etat(c) = 'supprime' then return json_build_object('err', 'expire', 'etat', prive.etat(c)); end if;
  if prive.cat_etat(c) = 'archive' then return json_build_object('err', 'archive', 'etat', prive.etat(c)); end if;
  ferme := prive.cat_etat(c) = 'verrouille';   -- 1.66 : le compte test peut aussi rouvrir un catalogue fermé
  select valeur::jsonb into tar from prive.reglages where cle = 'tarifs';
  n := jsonb_array_length(tar);
  if p_formule is null or p_formule < 1 or p_formule > n then return json_build_object('err', 'formule'); end if;
  select min(i) into k0 from generate_series(1, n) i where c.pages <= (tar -> (i - 1) ->> 0)::int;
  if k0 is null or p_formule < k0 then return json_build_object('err', 'formule_petite', 'min', k0); end if;
  haut := (tar -> (p_formule - 1) ->> 0)::int;
  bas := case when p_formule = 1 then 1 else (tar -> (p_formule - 2) ->> 0)::int + 1 end;
  px := (tar -> (p_formule - 1) ->> 1)::int;
  perform prive.offre_rendre(p_id);
  update public.catalogues set
    test_formule = p_formule, prix = 0, prix_base = null, achat = null, wave_ref = null, formule = null,
    statut = case when p_formule = 1 then 'gratuit' else 'paye' end, gratuit = p_formule = 1,
    pages_ok = greatest(c.pages, case when p_formule = 1 then least(c.pages, haut) else bas end),
    paye_le = case when ferme then now() when p_formule = 1 then paye_le else coalesce(paye_le, now()) end,
    prolonge_jours = case when ferme then 0 else prolonge_jours end,
    motif = 'Compte test · formule ' || p_formule || ' (' || case when px = 0 then 'gratuite' else px || ' F' end || ')',
    maj_le = now()
   where id = p_id returning * into c;
  return prive.etat(c);
end $$;
create or replace function public.admin_bon_premier(p_compte uuid, p_motif text default null) returns json
 language plpgsql security definer set search_path to 'public' as $$
declare i bigint; b text;
begin
  perform public.admin_exiger(3);
  if not exists (select 1 from prive.acces where compte = p_compte) then raise exception 'compte'; end if;
  if prive.deja_achete(p_compte) then raise exception 'deja_achete'; end if;
  if exists (select 1 from prive.cat_offres where compte = p_compte and genre = 'premier' and annule_le is null) then raise exception 'premier_deja'; end if;
  insert into prive.cat_offres(compte, montant, motif, par, genre)
    values (p_compte, 1000, nullif(left(regexp_replace(trim(coalesce(p_motif, '')), '[\r\n<>]', ' ', 'g'), 120), ''), auth.uid(), 'premier')
    returning id into i;
  select boutique into b from public.comptes where id = p_compte;
  perform public.admin_noter('bon_premier_mois', '1000 F · ' || coalesce(b, p_compte::text));
  return json_build_object('id', i, 'montant', 1000);
end $$;
revoke all on function public.admin_bon_premier(uuid, text) from public, anon;
grant execute on function public.admin_bon_premier(uuid, text) to authenticated;
create or replace function public.admin_paiement_confirmer(p_serie text, p_montant integer, p_txn text default null, p_payeur text default null) returns json
 language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues; t text; py text;
begin
  perform public.admin_exiger(3);
  t := nullif(upper(regexp_replace(trim(coalesce(p_txn, '')), '\s+', '', 'g')), '');
  if t is not null and t !~ '^[A-Z0-9._/-]{4,40}$' then raise exception 'txn'; end if;
  if t is not null and exists (select 1 from prive.paiements where wave_txn = t) then raise exception 'txn_deja'; end if;
  py := nullif(regexp_replace(coalesce(p_payeur, ''), '\D', '', 'g'), '');
  if py is not null and py !~ '^\d{8,15}$' then raise exception 'payeur'; end if;
  select * into c from public.catalogues where serie = upper(trim(p_serie)) for update;
  if not found then raise exception 'catalogue'; end if;
  if c.supprime_le is not null or c.pages_effacees_le is not null then raise exception 'supprime'; end if;
  if c.statut not in ('declare', 'a_payer') or c.prix <= 0 then raise exception 'statut'; end if;
  if p_montant is distinct from c.prix then raise exception 'montant'; end if;
  if c.achat = 'difference' and c.declare_le is null and prive.cat_etat(c) <> 'valable' then raise exception 'ferme_difference'; end if;
  perform set_config('vigie.paie_txn', coalesce(t, ''), true);
  perform set_config('vigie.paie_payeur', coalesce(py, ''), true);
  c := prive.acheter_fin(c.id, auth.uid(), null);
  perform set_config('vigie.paie_txn', '', true);
  perform set_config('vigie.paie_payeur', '', true);
  perform public.admin_noter('paiement_confirme', c.serie || ' · ' || p_montant || ' F · ' || coalesce(c.boutique, c.tel));
  return prive.etat(c);
end $$;
create or replace function public.admin_catalogue_rouvrir(p_serie text) returns json
 language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues; v public.catalogues; pr int;
begin
  perform public.admin_exiger(3);
  select * into c from public.catalogues where serie = upper(trim(p_serie)) for update;
  if not found then raise exception 'catalogue'; end if;
  if c.supprime_le is not null or c.pages_effacees_le is not null or prive.cat_etat(c) = 'supprime' then raise exception 'supprime'; end if;
  if c.bloque then raise exception 'en_pause'; end if;
  if prive.cat_etat(c) <> 'archive' then raise exception 'pas_archive'; end if;
  if c.statut = 'refuse' then update public.catalogues set statut = 'a_payer', wave_ref = null, declare_le = null, motif = 'Réouverture avec le même lien' where id = c.id; end if;
  update public.catalogues set mois = 1 where id = c.id;
  pr := greatest(coalesce(prive.prix(c.pages), 0), prive.prix_premier());
  v := prive.couverture(c.compte, c.id, pr);
  if v.id is not null then perform prive.couvrir(c.id, v.id);
    perform public.admin_noter('catalogue_rouvert', c.serie || ' · formule déjà payée avec ' || v.serie || ' · ' || coalesce(c.boutique, c.tel));
  else
    perform prive.acheter(c.id, pr, 'reouverture', c.pages, null);
    perform prive.offre_appliquer(c.id);
  end if;
  select * into c from public.catalogues where id = c.id;
  return (prive.etat(c)::jsonb || jsonb_build_object('boutique', c.boutique, 'tel', c.tel))::json;
end $$;
revoke all on function public.admin_catalogue_rouvrir(text) from public, anon;
grant execute on function public.admin_catalogue_rouvrir(text) to authenticated;
create or replace function public.admin_catalogue_formule(p_serie text, p_formule integer, p_recu integer default 0, p_motif text default null) returns json
 language plpgsql security definer set search_path to 'public' as $$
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
  if prive.cat_etat(c) = 'valable' and prive.prix_acquis(c) > px then raise exception 'formule_moins'; end if;
  p_motif := nullif(left(regexp_replace(trim(coalesce(p_motif, '')), '[\r\n<>]', ' ', 'g'), 120), '');
  garde := prive.prix_acquis(c) > 0 and c.paye_le is not null and prive.cat_fin(c) > now();
  if r > 0 and ((garde and prive.prix_acquis(c) = px) or (prive.couverture(c.compte, c.id, px)).id is not null) then
    raise exception 'deja_payee';
  end if;
  perform prive.offre_rendre(c.id);
  d0 := c.duree_jours;
  update public.catalogues set formule = p_formule, statut = 'paye', prix = 0, prix_base = null, achat = null, wave_ref = null, test_formule = null,
    pages_ok = case when garde then pages_ok else pages end, prolonge_jours = case when garde or c.pages_ok = 0 then prolonge_jours else 0 end,
    montant_paye = montant_paye + px, offert = offert + (px - r), paye_le = case when garde then c.paye_le else now() end, paye_par = auth.uid(),
    motif = coalesce(p_motif, case when r = 0 then 'Formule ' || prive.formule_nom(px) || ' offerte par VIGIE' else 'Formule ' || prive.formule_nom(px) || ' · ' || r || ' F reçus' end),
    maj_le = now() where id = c.id returning * into c;
  if garde and d0 is not null and c.duree_jours < d0 then
    update public.catalogues set duree_jours = d0 where id = c.id returning * into c;
  end if;
  perform public.admin_noter('formule_changee', c.serie || ' · formule ' || prive.formule_nom(px) || ' · ' || r || ' F reçus · ' || coalesce(c.boutique, c.tel));
  return json_build_object('serie', c.serie, 'formule', p_formule, 'pages_ok', c.pages_ok, 'duree', c.duree_jours,
                           'fin', prive.cat_fin(c), 'validite', prive.cat_etat(c));
end $$;
create or replace function public.admin_catalogue_modifier(p_serie text, p_jours integer default 0, p_bloque boolean default null) returns json
 language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues; retard int := 0;
begin
  perform public.admin_exiger(3);
  if coalesce(p_jours, 0) not between 0 and 90 then raise exception 'jours'; end if;
  select * into c from public.catalogues where serie = upper(trim(p_serie)) for update;
  if not found then raise exception 'catalogue'; end if;
  if c.supprime_le is not null or c.pages_effacees_le is not null then raise exception 'supprime'; end if;
  if coalesce(p_jours, 0) > 0 and prive.cat_fin(c) < now() then retard := ceil(extract(epoch from now() - prive.cat_fin(c)) / 86400.0)::int; end if;
  update public.catalogues set prolonge_jours = prolonge_jours + coalesce(p_jours, 0) + retard,
    bloque = coalesce(p_bloque, bloque), maj_le = now() where id = c.id returning * into c;
  perform public.admin_noter('catalogue_modifie', c.serie || ' · ' || coalesce(c.boutique, c.tel)
    || case when coalesce(p_jours, 0) > 0 then ' · +' || p_jours || ' j' else '' end
    || case when p_bloque is true then ' · en pause' when p_bloque is false then ' · remis en ligne' else '' end);
  return json_build_object('serie', c.serie, 'fin', prive.cat_fin(c), 'validite', prive.cat_etat(c), 'bloque', c.bloque);
end $$;
create or replace function public.admin_catalogue_supprimer(p_serie text, p_motif text default null, p_rendre_gratuit boolean default false, p_offrir boolean default false) returns json
 language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues; m int := 0;
begin
  perform public.admin_exiger(3);
  select * into c from public.catalogues where serie = upper(trim(p_serie)) for update;
  if not found then raise exception 'catalogue'; end if;
  if c.supprime_le is not null then raise exception 'deja_supprime'; end if;
  if c.statut = 'declare' then raise exception 'paiement_en_attente'; end if;
  p_motif := nullif(left(regexp_replace(trim(coalesce(p_motif, '')), '[\r\n<>]', ' ', 'g'), 120), '');
  if p_rendre_gratuit and length(coalesce(p_motif, '')) < 5 then raise exception 'motif_gratuit'; end if;
  perform prive.offre_rendre(c.id);
  update public.catalogues set supprime_le = now(), bloque = true, motif = coalesce(p_motif, 'Supprimé par VIGIE'),
    gratuit = case when p_rendre_gratuit then false else gratuit end,
    gratuit_pris_le = case when p_rendre_gratuit then null else gratuit_pris_le end, maj_le = now() where id = c.id;
  if p_offrir then
    m := greatest(c.montant_paye - c.offert, 0);
    if m >= 500 then
      insert into prive.cat_offres(compte, montant, motif, par) values (c.compte, m, 'Remplace ' || c.serie, auth.uid());
    else m := 0; end if;
  end if;
  perform public.admin_noter('catalogue_supprime', c.serie || ' · ' || coalesce(c.boutique, c.tel)
    || case when p_rendre_gratuit and c.gratuit then ' · gratuit rendu : ' || p_motif else '' end
    || case when m > 0 then ' · ' || m || ' F offerts' else '' end);
  return json_build_object('serie', c.serie, 'gratuit_rendu', p_rendre_gratuit and c.gratuit, 'offert', m);
end $$;
create or replace function public.admin_gratuit_ajouter(p_compte uuid, p_motif text default null) returns json
 language plpgsql security definer set search_path to 'public' as $$
declare i bigint; b text; l timestamptz;
begin
  perform public.admin_exiger(3);
  if not exists (select 1 from prive.acces where compte = p_compte) then raise exception 'compte'; end if;
  p_motif := nullif(left(regexp_replace(trim(coalesce(p_motif, '')), '[\r\n<>]', ' ', 'g'), 120), '');
  if length(coalesce(p_motif, '')) < 5 then raise exception 'motif_gratuit'; end if;
  if exists (select 1 from prive.cat_offres where compte = p_compte and genre = 'gratuit' and utilise_le is null and annule_le is null) then
    raise exception 'gratuit_deja';
  end if;
  if prive.gratuit_bloque(p_compte, null) is null then raise exception 'gratuit_possible'; end if;
  insert into prive.cat_offres(compte, montant, motif, par, genre) values (p_compte, 0, p_motif, auth.uid(), 'gratuit') returning id into i;
  l := prive.gratuit_bloque(p_compte, null);
  insert into prive.push_auto (compte, genre, cle, titre, texte, ecran, pas_avant, expire_le)
    values (p_compte, 'gratuit', 'gratuit:bon:' || i, 'VIGIE vous offre un catalogue gratuit',
      case when l is null then 'Vous pouvez créer un autre catalogue gratuit, pour 30 jours. Choisissez vos articles et envoyez-le à vos clientes sur WhatsApp.'
           else 'Vous pourrez créer un autre catalogue gratuit à partir du ' || prive.push_jour(l) || ', à la fin de votre catalogue gratuit en cours.' end,
      'catalogue', prive.push_matin(now()), now() + interval '3 days') on conflict (cle) do nothing;
  select boutique into b from public.comptes where id = p_compte;
  perform public.admin_noter('gratuit_ajoute', coalesce(b, p_compte::text) || ' · ' || p_motif);
  return json_build_object('id', i, 'possible_le', l);
end $$;
revoke all on function public.admin_gratuit_ajouter(uuid, text) from public, anon;
grant execute on function public.admin_gratuit_ajouter(uuid, text) to authenticated;
create or replace function public.admin_gratuits(p_compte uuid) returns table(serie text, pris_le timestamptz, rendu_le timestamptz, motif text, ancien_compte boolean)
 language plpgsql stable security definer set search_path to 'public' as $$
begin
  perform public.admin_exiger(1);
  return query select g.serie, g.pris_le, g.rendu_le, g.motif, g.compte is distinct from p_compte from prive.gratuits_pris g
   where g.compte = p_compte or g.tel_h = prive.tel_empreinte((select a.tel from prive.acces a where a.compte = p_compte)) order by g.pris_le desc limit 30;
end $$;
revoke all on function public.admin_gratuits(uuid) from public, anon;
grant execute on function public.admin_gratuits(uuid) to authenticated;
create or replace function public.admin_comptes_proches(p_compte uuid default null)
 returns table(compte uuid, boutique text, tel text, cree_le timestamptz, gratuit boolean, autre uuid, autre_boutique text, autre_tel text, autre_cree_le timestamptz, autre_gratuit boolean, raisons text[])
 language plpgsql stable security definer set search_path to 'public' as $$
begin
  perform public.admin_exiger(1);
  return query with ap as (select i.id as install, i.compte from public.installs i where i.compte is not null
      union select a.install, a.compte from prive.push_abos a where a.compte is not null and a.install is not null),
    nom as (select c.id, regexp_replace(lower(coalesce(c.boutique, '')), '[^a-z0-9]', '', 'g') as n from public.comptes c),
    p as (select x.compte as a, y.compte as b, 'telephone' as q from ap x join ap y on x.install = y.install and x.compte <> y.compte
      union select x.compte, y.compte, 'payeur' from prive.paiements x join prive.paiements y on x.payeur = y.payeur and x.compte <> y.compte
      union select x.compte, y.compte, 'payeur' from prive.paiements x join prive.acces y on length(x.payeur) >= 10 and right(x.payeur, 10) = right(y.tel, 10) and x.compte <> y.compte
      union select x.id, y.id, 'nom' from nom x join nom y on x.n = y.n and length(x.n) >= 4 and x.id <> y.id
      union select t.compte, y.compte, 'ancien_numero' from prive.tel_changements t join prive.acces y on right(t.ancien, 10) = right(y.tel, 10) and t.compte <> y.compte),
    q as (select p.a, p.b, p.q from p union select p.b, p.a, p.q from p),
    z as (select q.a, q.b, array_agg(distinct q.q order by q.q) as r from q group by 1, 2)
    select c.id, c.boutique, c.tel, c.cree_le, exists (select 1 from prive.gratuits_pris g where g.compte = c.id and g.rendu_le is null),
           d.id, d.boutique, d.tel, d.cree_le, exists (select 1 from prive.gratuits_pris g where g.compte = d.id and g.rendu_le is null), z.r
      from z join public.comptes c on c.id = z.a join public.comptes d on d.id = z.b
     where case when p_compte is null then z.a < z.b else z.a = p_compte end
       and not (exists (select 1 from prive.comptes_test t where t.compte = z.a) and exists (select 1 from prive.comptes_test t where t.compte = z.b))
     order by greatest(c.cree_le, d.cree_le) desc limit 100;
end $$;
revoke all on function public.admin_comptes_proches(uuid) from public, anon;
grant execute on function public.admin_comptes_proches(uuid) to authenticated;
drop function if exists public.admin_catalogues(text, text);
create function public.admin_catalogues(p_statut text default null, p_q text default '')
 returns table(serie text, id text, titre text, boutique text, tel text, client text, pages integer, pages_ok integer, prix integer, montant_paye integer, statut text, wave_ref text, motif text, cree_le timestamptz, declare_le timestamptz, paye_le timestamptz, paye_par text, disposition smallint, activite text, validite text, fin timestamptz, suppr timestamptz, gratuit boolean, bloque boolean, offert integer, prolonge_jours integer, supprime_le timestamptz, depart_max timestamptz, limite timestamptz, articles integer, mois smallint, achat text, duree integer)
 language plpgsql stable security definer set search_path to 'public' as $$
declare q text := lower(trim(coalesce(p_q, '')));
begin
  perform public.admin_exiger(1);
  return query select c.serie, c.id, c.titre, c.boutique, c.tel, a.serie, c.pages, c.pages_ok, c.prix, c.montant_paye,
      c.statut, c.wave_ref, c.motif, c.cree_le, c.declare_le, c.paye_le, coalesce(m.nom, u.email::text), c.disposition, co.activite,
      prive.cat_etat(c), prive.cat_fin(c), prive.cat_suppr(c),
      c.gratuit, c.bloque, c.offert, c.prolonge_jours, c.supprime_le, case when prive.cat_attend(c) then prive.cat_depart_max(c) end, prive.cat_limite(c), c.articles, c.mois, c.achat, coalesce(c.duree_jours, 30)
    from public.catalogues c left join prive.acces a on a.compte = c.compte left join public.comptes co on co.id = c.compte
      left join public.admins m on m.id = c.paye_par left join auth.users u on u.id = c.paye_par
    where (p_statut is null or c.statut = p_statut)
      and (q = '' or lower(coalesce(c.boutique, '')) like '%' || q || '%' or c.tel like '%' || q || '%'
           or lower(c.serie) like '%' || q || '%' or lower(coalesce(a.serie, '')) like '%' || q || '%'
           or lower(coalesce(c.wave_ref, '')) like '%' || q || '%')
    order by (c.statut = 'declare') desc, c.declare_le desc nulls last, c.cree_le desc limit 300;
end $$;
revoke all on function public.admin_catalogues(text, text) from public, anon;
grant execute on function public.admin_catalogues(text, text) to authenticated;
create or replace function prive.push_planifier_jour() returns integer language plpgsql security definer set search_path to 'public' as $$
declare n int := 0; k int; r record;
begin
  for r in
    select c.compte, min(prive.cat_fin(c)) fin, count(*) nb,
           string_agg(c.id || '@' || to_char(prive.cat_fin(c), 'YYYYMMDD'), ',' order by c.id) ids,
           (array_agg(c.serie order by prive.cat_fin(c)))[1] serie
      from public.catalogues c
     where c.supprime_le is null and c.compte is not null and c.pages_ok > 0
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
        || '. Après, vos clientes ne pourront plus commander dessus. Renouvelez-le dès maintenant : vos jours restants sont gardés.',
      'catalogue', jsonb_build_object('cats', to_jsonb(string_to_array(r.ids, ',')), 'fin', r.fin, 'nb', r.nb),
      prive.push_matin(now()), r.fin)
    on conflict (cle) do nothing;
    get diagnostics k = row_count; n := n + k;
  end loop;
  return n;
end $$;
create or replace function prive.push_expires() returns integer language plpgsql security definer set search_path to 'public' as $$
declare n int := 0; k int; r record;
begin
  update prive.push_auto a set etat = 'saute', motif = 'rouvert' where a.genre = 'fin' and a.etat = 'attente' and a.donnees ? 'expires'
    and not exists (select 1 from public.catalogues c where a.donnees->'expires' ? (c.id || '@' || to_char(prive.cat_fin(c), 'YYYYMMDD'))
                     and prive.cat_etat(c) = 'verrouille' and c.statut <> 'declare' and not c.bloque);
  for r in
    select c.compte, min(prive.cat_limite(c)) lim, count(*) nb, (array_agg(c.serie order by prive.cat_fin(c)))[1] serie,
           string_agg(c.id || '@' || to_char(prive.cat_fin(c), 'YYYYMMDD'), ',' order by c.id) ids
      from public.catalogues c
     where c.supprime_le is null and c.compte is not null and c.pages_ok > 0 and not c.bloque and c.statut <> 'declare'
       and prive.cat_etat(c) = 'verrouille' and prive.cat_fin(c) > now() - interval '1 day'
       and not exists (select 1 from prive.push_auto x where x.genre = 'fin' and x.donnees->'expires' ? (c.id || '@' || to_char(prive.cat_fin(c), 'YYYYMMDD')))
     group by c.compte
  loop
    insert into prive.push_auto (compte, genre, cle, titre, texte, ecran, donnees, pas_avant, expire_le)
    values (r.compte, 'fin', 'expire:' || md5(r.ids),
      case when r.nb > 1 then r.nb || ' catalogues ont expiré' else 'Votre catalogue a expiré' end,
      case when r.nb > 1 then 'Vos clientes ne peuvent plus ouvrir ces catalogues.' else 'Vos clientes ne peuvent plus ouvrir votre catalogue ' || coalesce(r.serie, '') || '.' end
        || ' Payez avant le ' || prive.push_jour(r.lim) || ' pour le rouvrir avec le même lien.',
      'catalogue', jsonb_build_object('expires', to_jsonb(string_to_array(r.ids, ',')), 'limite', r.lim, 'nb', r.nb), prive.push_matin(now()), r.lim)
    on conflict (cle) do nothing;
    get diagnostics k = row_count; n := n + k;
  end loop;
  return n;
end $$;
revoke all on function prive.push_expires() from public, anon, authenticated, service_role;
revoke all on function public.vg_catalogue_en_ligne(text, timestamptz), public.vg_catalogue_signe(text), public.vg_catalogue_pas_en_ligne(text),
  public.vg_acces_lot(integer), public.vg_acces_ferme(text), public.vg_acces_fait(text, boolean) from public, anon, authenticated;
grant execute on function public.vg_catalogue_en_ligne(text, timestamptz), public.vg_catalogue_signe(text), public.vg_catalogue_pas_en_ligne(text),
  public.vg_acces_lot(integer), public.vg_acces_ferme(text), public.vg_acces_fait(text, boolean) to service_role;
revoke all on function prive.cat_lancer(text, timestamptz), prive.acces_a_faire() from public;
revoke all on function prive.offre_rendre(text), prive.acheter(text, int, text, int, text), prive.acheter_fin(text, uuid, text), prive.deja_achete(uuid) from public;
insert into prive.reglages(cle, valeur) values ('tarifs', '[[3,0],[8,2000],[25,4000]]'), ('durees', '[30,30,30]'), ('packs', '[0,5000,10000]'),
  ('actifs', '[1,1,2]'), ('renouveler_jours', '7'), ('formules', '["Découverte","Essentiel","Pro"]')
  on conflict (cle) do update set valeur = excluded.valeur;
alter table public.catalogues
  add column if not exists articles integer,                       -- nombre exact d'articles (appli 1.66)
  add column if not exists mois smallint not null default 1;
alter table public.catalogues drop constraint if exists catalogues_achat_ck;
alter table public.catalogues add constraint catalogues_achat_ck check (achat in ('difference', 'reouverture', 'renouvellement'));
alter table public.catalogues drop constraint if exists catalogues_mois_ck;
alter table public.catalogues add constraint catalogues_mois_ck check (mois in (1, 3));
update public.catalogues set pages = ceil(pages * coalesce(disposition, 4) / 4.0)::int,
  pages_ok = case when pages_ok > 0 then ceil(pages_ok * coalesce(disposition, 4) / 4.0)::int else pages_ok end
 where coalesce(disposition, 4) < 4 and articles is null and supprime_le is null and pages > 0;
create or replace function prive.pages_max(c public.catalogues) returns integer language sql immutable as $$
  select greatest(c.pages_ok, ceil(c.pages_ok * 4.0 / coalesce(c.disposition, 4))::int) $$;
create or replace function prive.formule_rang(p_prix integer) returns integer language sql stable set search_path to 'public' as $$
  select coalesce((select (i - 1)::int from jsonb_array_elements((select valeur::jsonb from prive.reglages where cle = 'tarifs')) with ordinality t(v, i)
                    where (v->>1)::int = p_prix order by i limit 1), 1) $$;
create or replace function prive.formule_nom(p_prix integer) returns text language sql stable set search_path to 'public' as $$
  select coalesce((select valeur::jsonb from prive.reglages where cle = 'formules')->>prive.formule_rang(p_prix), 'Formule ' || (prive.formule_rang(p_prix) + 1)) $$;
create or replace function prive.packs_json() returns json language sql stable set search_path to 'public' as $$
  select valeur::json from prive.reglages where cle = 'packs' $$;
create or replace function prive.prix_duree(p_prix integer, p_mois integer) returns integer language sql stable set search_path to 'public' as $$
  select case when coalesce(p_prix, 0) <= 0 then coalesce(p_prix, 0) else (p_mois / 3) * k.pk + (p_mois % 3) * p_prix end
    from (select coalesce(nullif(((select valeur::jsonb from prive.reglages where cle = 'packs')->>prive.formule_rang(p_prix))::int, 0), 3 * p_prix) as pk) k $$;
create or replace function prive.prix_mois_seul(c public.catalogues) returns integer language sql stable set search_path to 'public' as $$
  select greatest(coalesce(prive.prix(c.pages), 0), prive.prix_premier()) $$;
create or replace function prive.mois_restants(c public.catalogues) returns integer language sql stable set search_path to 'public' as $$
  select greatest(1, ceil(((extract(epoch from prive.cat_fin(c) - now()) / 86400.0)::numeric - coalesce(c.prolonge_jours, 0)) / 30.0 - 0.001)::int) $$;
create or replace function prive.limite_actifs(p_prix integer) returns integer language sql stable set search_path to 'public' as $$
  select coalesce(((select valeur::jsonb from prive.reglages where cle = 'actifs')->>prive.formule_rang(coalesce(p_prix, 0)))::int, 1) $$;
create or replace function prive.actif(c public.catalogues) returns boolean language sql stable set search_path to 'public' as $$
  select c.supprime_le is null and c.pages_ok > 0 and prive.cat_etat(c) = 'valable' $$;
create or replace function prive.actifs_n(p_compte uuid, p_id text) returns integer language sql stable set search_path to 'public' as $$
  select count(*)::int from public.catalogues x where x.compte = p_compte and x.id is distinct from p_id and prive.actif(x) $$;
create or replace function prive.actifs_max(p_compte uuid, p_id text, p_prix integer) returns integer language sql stable set search_path to 'public' as $$
  select greatest(prive.limite_actifs(p_prix), coalesce((select max(prive.limite_actifs(prive.prix_acquis(x))) from public.catalogues x
    where x.compte = p_compte and x.id is distinct from p_id and prive.actif(x)), 0)) $$;
create or replace function prive.actifs_bloque(p_compte uuid, p_id text, p_prix integer) returns boolean language sql stable set search_path to 'public' as $$
  select not exists (select 1 from prive.comptes_test t where t.compte = p_compte)
     and prive.actifs_n(p_compte, p_id) + 1 > prive.actifs_max(p_compte, p_id, p_prix) $$;
create or replace function prive.groupe_n(x public.catalogues, p_id text) returns integer language sql stable set search_path to 'public' as $$
  select count(*)::int from public.catalogues g where g.compte = x.compte and g.id is distinct from p_id and prive.actif(g) and not g.gratuit
     and coalesce(g.couvert_par, g.serie) = coalesce(x.couvert_par, x.serie) $$;
create or replace function prive.cmd_articles(c public.catalogues) returns table(nom text, qte bigint, montant bigint, commandes bigint) language sql stable set search_path to 'public' as $$
  select max(coalesce(a->>'n', a->>'nom', a->>'f')), sum(greatest(coalesce((a->>'q')::numeric, 0), 0))::bigint,
         sum(greatest(coalesce((a->>'q')::numeric, 0), 0) * greatest(coalesce((a->>'p')::numeric, 0), 0))::bigint, count(distinct m.id)
    from prive.cat_commandes m, jsonb_array_elements(case when jsonb_typeof(m.articles) = 'array' then m.articles else '[]' end) a
   where m.catalogue = c.id and m.quand < prive.cat_fin(c) group by coalesce(a->>'f', a->>'n', a->>'nom') $$;
create or replace function prive.bilan(c public.catalogues) returns json language sql stable set search_path to 'public' as $$
  select json_build_object('n', count(*), 'm', coalesce(sum(m.montant), 0), 'top', (select x.nom from prive.cmd_articles(c) x order by x.qte desc, x.nom limit 1))
    from prive.cat_commandes m where m.catalogue = c.id and m.quand < prive.cat_fin(c) $$;
create or replace function prive.stats(c public.catalogues) returns json language sql stable set search_path to 'public' as $$
  select case when prive.limite_actifs(prive.prix_acquis(c)) > 1 then json_build_object(
    'panier', (select coalesce(round(avg(m.montant)), 0) from prive.cat_commandes m where m.catalogue = c.id and m.quand < prive.cat_fin(c)),
    'articles', (select coalesce(json_agg(json_build_object('n', x.nom, 'q', x.qte, 'm', x.montant, 'c', x.commandes)), '[]'::json) from (select * from prive.cmd_articles(c) y order by y.qte desc, y.nom limit 10) x),
    'semaines', (select coalesce(json_agg(json_build_object('d', w.d, 'n', w.n, 'm', w.m) order by w.d), '[]'::json) from (
        select date_trunc('week', m.quand at time zone 'Africa/Abidjan')::date d, count(*) n, sum(m.montant) m from prive.cat_commandes m
         where m.catalogue = c.id and m.quand < prive.cat_fin(c) group by 1 order by 1 desc limit 8) w),
    'jours', (select coalesce(json_agg(json_build_object('j', w.j, 'n', w.n) order by w.j), '[]'::json) from (
        select extract(isodow from m.quand at time zone 'Africa/Abidjan')::int j, count(*) n from prive.cat_commandes m
         where m.catalogue = c.id and m.quand < prive.cat_fin(c) group by 1) w)) end $$;
create or replace function prive.renouveler_le(c public.catalogues) returns timestamptz language sql stable set search_path to 'public' as $$
  select prive.cat_fin(c) - make_interval(days => coalesce((select valeur::int from prive.reglages where cle = 'renouveler_jours'), 7)) $$;
create or replace function prive.renouvelable(c public.catalogues) returns boolean language sql stable set search_path to 'public' as $$
  select prive.actif(c) and not c.bloque and c.debut_le is not null and now() >= prive.renouveler_le(c)
     and (c.statut in ('paye', 'gratuit') or (c.statut in ('a_payer', 'refuse') and c.achat is not distinct from 'renouvellement')) $$;
drop function if exists public.vg_catalogue_devis(uuid, text, integer, text, integer);
create or replace function public.vg_catalogue_devis(p_compte uuid, p_id text, p_pages integer, p_titre text, p_disposition integer, p_articles integer default null) returns json
 language plpgsql security definer set search_path to 'public' as $$
declare r json; c0 public.catalogues;
begin
  if p_disposition is null or p_disposition not in (1, 2, 4) or p_id is null or p_id !~ '^[a-z0-9]{12}$' then
    return json_build_object('err', 'donnees');
  end if;
  if p_articles is not null and (p_articles < 1 or p_articles > p_pages * 4) then return json_build_object('err', 'donnees'); end if;
  if p_articles is null then p_pages := ceil(p_pages * p_disposition / 4.0)::int; end if;
  perform pg_advisory_xact_lock(hashtext('vigie_cat_' || p_id));
  select * into c0 from public.catalogues where id = p_id;
  if found and c0.compte <> p_compte then return json_build_object('err', 'identifiant'); end if;
  r := public.vg_catalogue_devis(p_compte, p_id, p_pages, p_titre);
  if r->>'err' is not null then return r; end if;
  if c0.statut is distinct from 'declare' then
    update public.catalogues set disposition = p_disposition,
      articles = case when prive.cat_etat(c0) = 'verrouille' then coalesce(articles, p_articles) else coalesce(p_articles, articles) end where id = p_id and compte = p_compte;
  end if;
  if prive.offre_appliquer(p_id) then
    select prive.etat(c) into r from public.catalogues c where c.id = p_id;
  end if;
  if p_articles is not null then select prive.etat(c) into r from public.catalogues c where c.id = p_id; end if;
  return (r::jsonb || jsonb_build_object('disposition', p_disposition))::json;
end $$;
revoke all on function public.vg_catalogue_devis(uuid, text, integer, text, integer, integer) from public, anon, authenticated;
grant execute on function public.vg_catalogue_devis(uuid, text, integer, text, integer, integer) to service_role;
create or replace function public.vg_catalogue_renouveler(p_compte uuid, p_id text) returns json
 language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues;
begin
  perform pg_advisory_xact_lock(hashtext('vigie_cat_' || p_id));
  select * into c from public.catalogues where id = p_id and compte = p_compte for update;
  if not found then return json_build_object('err', 'identifiant'); end if;
  if c.bloque then return json_build_object('err', 'bloque'); end if;
  if c.statut = 'declare' then return prive.etat(c); end if;
  if prive.cat_etat(c) <> 'valable' then return json_build_object('err', 'expire', 'etat', prive.etat(c)); end if;
  if not prive.renouvelable(c) then return json_build_object('err', 'trop_tot', 'le', prive.renouveler_le(c), 'etat', prive.etat(c)); end if;
  perform prive.acheter(p_id, prive.prix_mois_seul(c), 'renouvellement', c.pages, null);
  perform prive.offre_appliquer(p_id);
  select * into c from public.catalogues where id = p_id;
  return prive.etat(c);
end $$;
create or replace function public.vg_catalogue_mois(p_compte uuid, p_id text, p_mois integer) returns json
 language plpgsql security definer set search_path to 'public' as $$
declare c public.catalogues; b int;
begin
  if p_mois is null or p_mois not in (1, 3) then return json_build_object('err', 'donnees'); end if;
  perform pg_advisory_xact_lock(hashtext('vigie_cat_' || p_id));
  select * into c from public.catalogues where id = p_id and compte = p_compte for update;
  if not found then return json_build_object('err', 'identifiant'); end if;
  if c.statut not in ('a_payer', 'refuse') or c.achat is not distinct from 'difference' or c.bloque then return prive.etat(c); end if;
  if c.mois = p_mois then return prive.etat(c); end if;
  perform prive.offre_rendre(p_id);
  b := prive.prix_duree(prive.prix_mois_seul(c), p_mois);
  update public.catalogues set mois = p_mois, prix = b, prix_base = b, statut = 'a_payer', wave_ref = null, declare_le = null,
    motif = case achat when 'reouverture' then 'Réouverture avec le même lien' when 'renouvellement' then 'Renouvellement, jours restants gardés' end, maj_le = now() where id = p_id;
  perform prive.offre_appliquer(p_id);
  select * into c from public.catalogues where id = p_id;
  return prive.etat(c);
end $$;
revoke all on function public.vg_catalogue_renouveler(uuid, text), public.vg_catalogue_mois(uuid, text, integer) from public, anon, authenticated;
grant execute on function public.vg_catalogue_renouveler(uuid, text), public.vg_catalogue_mois(uuid, text, integer) to service_role;
create or replace function public.vg_catalogue_tarifs() returns json language sql stable security definer set search_path to 'public' as $$
  select json_build_object('tarifs', (select valeur::json from prive.reglages where cle = 'tarifs'),
                           'durees', (select valeur::json from prive.reglages where cle = 'durees'),
                           'packs', prive.packs_json(), 'actifs', (select valeur::json from prive.reglages where cle = 'actifs'),
                           'formules', (select valeur::json from prive.reglages where cle = 'formules'),
                           'couverture', coalesce((select valeur from prive.reglages where cle = 'couverture'), 'meme')) $$;
insert into prive.reglages(cle, valeur) values ('offre_le', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')) on conflict (cle) do nothing;
alter table prive.paiements add column if not exists mois smallint, add column if not exists achat text;
create or replace function prive.offre_json() returns json language sql stable set search_path to 'public' as $$
  select json_build_object(
    'tarifs', (select valeur::json from prive.reglages where cle = 'tarifs'), 'durees', (select valeur::json from prive.reglages where cle = 'durees'),
    'packs', prive.packs_json(), 'actifs', (select valeur::json from prive.reglages where cle = 'actifs'),
    'formules', (select valeur::json from prive.reglages where cle = 'formules'), 'renouveler', (select valeur::int from prive.reglages where cle = 'renouveler_jours'),
    'depuis', (select valeur from prive.reglages where cle = 'offre_le')) $$;
create or replace function public.admin_offre(p_tarifs jsonb default null, p_packs jsonb default null) returns json language plpgsql security definer set search_path to 'public' as $$
declare k int; i int; pa int := 0; pp int := -1; a numeric; p numeric; q numeric;
begin
  perform public.admin_exiger(case when p_tarifs is null and p_packs is null then 1 else 3 end);
  if p_tarifs is not null or p_packs is not null then
    k := jsonb_array_length((select valeur::jsonb from prive.reglages where cle = 'formules'));
    if p_tarifs is null or p_packs is null or jsonb_typeof(p_tarifs) <> 'array' or jsonb_typeof(p_packs) <> 'array' then raise exception 'tarifs'; end if;
    if jsonb_array_length(p_tarifs) <> k or jsonb_array_length(p_packs) <> k then raise exception 'tarifs'; end if;
    for i in 0..k - 1 loop
      if jsonb_typeof(p_tarifs->i) <> 'array' or jsonb_array_length(p_tarifs->i) <> 2 or jsonb_typeof(p_tarifs->i->0) <> 'number' or jsonb_typeof(p_tarifs->i->1) <> 'number'
         or jsonb_typeof(p_packs->i) <> 'number' then raise exception 'tarifs'; end if;
      a := (p_tarifs->i->>0)::numeric; p := (p_tarifs->i->>1)::numeric; q := (p_packs->>i)::numeric;
      if a <> floor(a) or p <> floor(p) or q <> floor(q) or a <= pa or a > 120 or p <= pp or p > 1000000 then raise exception 'tarifs'; end if;
      if (i = 0 and (p <> 0 or q <> 0)) or (i > 0 and (q < p or q > 3 * p)) then raise exception 'pack'; end if;
      pa := a; pp := p;
    end loop;
    insert into prive.reglages values ('tarifs', p_tarifs::text), ('packs', p_packs::text) on conflict (cle) do update set valeur = excluded.valeur;
    perform public.admin_noter('tarifs', p_tarifs::text || ' · 3 mois ' || p_packs::text);
  end if;
  return prive.offre_json();
end $$;
revoke all on function public.admin_offre(jsonb, jsonb) from public, anon;
grant execute on function public.admin_offre(jsonb, jsonb) to authenticated;
revoke all on function prive.offre_json() from public, anon, authenticated;
create or replace function public.admin_catalogues_chiffres() returns json language plpgsql stable security definer set search_path to 'public' as $$
begin
  perform public.admin_exiger(2);
  return (select json_build_object('total', count(*), 'payants', count(*) filter (where montant_paye - offert > 0),
    'attente', count(*) filter (where statut = 'declare'), 'a_payer', count(*) filter (where statut = 'a_payer'),
    'encaisse', coalesce(sum(montant_paye - offert), 0),
    'encaisse_mois', (select coalesce(sum(p.montant), 0) from prive.paiements p where p.recu_le >= date_trunc('month', now())),
    'offert', coalesce(sum(offert), 0))
    from public.catalogues);
end $$;
CREATE OR REPLACE FUNCTION public.admin_tarifs(p_tarifs jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare e jsonb; prev int := 0; n int := 0;
begin
  perform public.admin_exiger(case when p_tarifs is null then 1 else 3 end);
  if p_tarifs is not null then
    if jsonb_typeof(p_tarifs) <> 'array' or jsonb_array_length(p_tarifs) is distinct from jsonb_array_length((select valeur::jsonb from prive.reglages where cle = 'formules')) then raise exception 'tarifs'; end if;
    for e in select * from jsonb_array_elements(p_tarifs) loop
      n := n + 1;
      if jsonb_typeof(e) <> 'array' or jsonb_array_length(e) <> 2 or jsonb_typeof(e->0) <> 'number' or jsonb_typeof(e->1) <> 'number'
         or (e->>0)::numeric <> floor((e->>0)::numeric) or (e->>1)::numeric <> floor((e->>1)::numeric)
         or (e->>0)::int <= prev or (e->>0)::int > 120 or (e->>1)::int not between 0 and 1000000 then
        raise exception 'tarifs';
      end if;
      prev := (e->>0)::int;
    end loop;
    insert into prive.reglages values ('tarifs', p_tarifs::text) on conflict (cle) do update set valeur = excluded.valeur;
    perform public.admin_noter('tarifs', p_tarifs::text);
  end if;
  return (select valeur::jsonb from prive.reglages where cle = 'tarifs');
end $function$;
drop function if exists public.admin_paiements(timestamptz, timestamptz);
CREATE OR REPLACE FUNCTION public.admin_paiements(p_du timestamp with time zone DEFAULT NULL::timestamp with time zone, p_au timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS TABLE(ref text, serie text, titre text, client text, boutique text, tel text, montant integer, pages integer, formule smallint, genre text, wave_txn text, payeur text, declare_le timestamp with time zone, recu_le timestamp with time zone, par text, par_role text, supprime boolean, remise_montant integer, remise_pct smallint, remise_genre text, txn_maj_le timestamp with time zone, txn_maj_par text, envois jsonb, mois smallint, achat text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.admin_exiger(2);
  return query select p.ref, p.serie, c.titre, a.serie, coalesce(c.boutique, p.boutique), coalesce(c.tel, p.tel), p.montant, p.pages, p.formule,
      p.genre, p.wave_txn, p.payeur, p.declare_le, p.recu_le, p.par_nom, p.par_role,
      (c.id is null or c.supprime_le is not null),
      o.montant, o.pct, o.genre, p.txn_maj_le, p.txn_maj_par, p.envois, p.mois, p.achat
    from prive.paiements p
    left join public.catalogues c on c.id = p.catalogue
    left join prive.acces a on a.compte = p.compte
    left join lateral (select sum(z.montant)::int montant, max(z.pct)::smallint pct, string_agg(distinct z.genre, ',') genre
                         from prive.cat_offres z where z.utilise_serie = p.serie and z.annule_le is null) o on true
   where (p_du is null or p.recu_le >= p_du) and (p_au is null or p.recu_le < p_au)
   order by p.recu_le desc limit 2000;
end $function$;
revoke all on function public.admin_paiements(timestamptz, timestamptz) from public, anon;
grant execute on function public.admin_paiements(timestamptz, timestamptz) to authenticated;
