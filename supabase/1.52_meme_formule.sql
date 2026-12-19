-- VIGIE 1.52 : on ne paie pas deux fois la même formule dans la même période (règle de Paul, 19 déc. 2026, 7 h 46)
--  * Une formule payée (2 000 F = 1 semaine, 3 000 F = 2 semaines, 5 000 F = 1 mois) couvre la boutique pendant
--    sa durée : tout autre catalogue de la même formule créé pendant cette durée est payé d'office (0 F), et se
--    termine le même jour que le catalogue payé.
--  * Réglage « couverture » : 'meme' (même formule seulement, réglage de départ) ou 'inferieure' (une formule payée
--    couvre aussi les formules plus petites). Choix de Paul (19 déc. 8 h 02) : même formule seulement.
--  * Les catalogues en attente de paiement de la même formule passent payés dès qu'un paiement est confirmé.
--  * Les paiements déjà annoncés (Wave envoyé, « en vérification ») ne sont pas touchés : le back office décide.
--  * Back office : « Changer de formule » refuse d'encaisser une formule déjà payée pour cette période.
--  * Les catalogues gratuits et les formules de compte test ne couvrent rien.

insert into prive.reglages values ('couverture', 'meme') on conflict (cle) do nothing;
alter table public.catalogues add column if not exists couvert_par text;

-- catalogue payé, encore valable, qui couvre un prix donné pour cette boutique (le plus long d'abord)
create or replace function prive.couverture(p_compte uuid, p_id text, p_prix int)
returns public.catalogues language sql stable set search_path = public as $$
  select x.* from public.catalogues x
   where x.compte = p_compte and x.id is distinct from p_id and coalesce(p_prix, 0) > 0
     and x.statut = 'paye' and not x.gratuit and not x.bloque and x.test_formule is null
     and x.supprime_le is null and x.pages_effacees_le is null and x.pages_ok > 0
     and prive.cat_etat(x) = 'valable'
     and case when (select valeur from prive.reglages where cle = 'couverture') = 'inferieure'
              then prive.prix(x.pages_ok) >= p_prix else prive.prix(x.pages_ok) = p_prix end
   order by prive.cat_fin(x) desc, x.cree_le limit 1
$$;

-- rend un catalogue payé grâce au catalogue qui le couvre : 0 F, même fin (sauf s'il finissait déjà plus tard)
create or replace function prive.couvrir(p_id text, p_cov text)
returns void language plpgsql security definer set search_path = public as $$
declare c public.catalogues; v public.catalogues; garde boolean;
begin
  select * into c from public.catalogues where id = p_id for update;
  select * into v from public.catalogues where id = p_cov;
  if c.id is null or v.id is null then return; end if;
  garde := c.statut = 'paye' and c.paye_le is not null and prive.cat_fin(c) >= prive.cat_fin(v);
  update public.catalogues set statut = 'paye', prix = 0, pages_ok = greatest(pages_ok, pages), wave_ref = null,
    paye_le = case when garde then c.paye_le else v.paye_le end, couvert_par = v.serie,
    motif = 'Formule déjà payée avec ' || v.serie || ', valable jusqu''au ' || to_char(prive.cat_fin(v) at time zone 'Africa/Abidjan', 'DD/MM/YYYY'),
    maj_le = now() where id = p_id;
  if not garde then
    update public.catalogues set duree_jours = v.duree_jours, prolonge_jours = coalesce(v.prolonge_jours, 0) where id = p_id;
  end if;
end $$;
revoke all on function prive.couvrir(text, text) from public, anon, authenticated;

-- dès qu'un catalogue devient payé : les autres catalogues en attente de paiement de la même formule passent payés
create or replace function prive.couvrir_trg() returns trigger
language plpgsql security definer set search_path = public as $$
declare x record;
begin
  if pg_trigger_depth() > 1 or new.statut <> 'paye' or old.statut = 'paye' or new.gratuit or new.test_formule is not null then return null; end if;
  for x in select c.id from public.catalogues c
            where c.compte = new.compte and c.id <> new.id and c.statut in ('a_payer', 'refuse') and c.prix > 0
              and not c.gratuit and not c.bloque and c.supprime_le is null and prive.cat_etat(c) = 'valable'
              and (prive.couverture(new.compte, c.id, prive.prix(c.pages))).id = new.id loop
    perform prive.couvrir(x.id, new.id);
  end loop;
  return null;
end $$;
revoke all on function prive.couvrir_trg() from public, anon, authenticated;
drop trigger if exists cat_couvrir on public.catalogues;
create trigger cat_couvrir after update of statut on public.catalogues for each row execute function prive.couvrir_trg();

-- devis : 1.52, une formule déjà payée pour la période n'est pas facturée une seconde fois
create or replace function public.vg_catalogue_devis(p_compte uuid, p_id text, p_pages integer, p_titre text)
 returns json language plpgsql security definer set search_path to 'public' as $function$
declare c public.catalogues; pr int; t text; b text; du int; v public.catalogues;
begin
  if p_id !~ '^[a-z0-9]{12}$' or p_pages is null or p_pages < 1 then return json_build_object('err', 'donnees'); end if;
  perform pg_advisory_xact_lock(hashtext('vigie_gratuit_' || p_compte::text));
  if prive.prix(p_pages) is null then return json_build_object('err', 'pages'); end if;
  pr := prive.prix_compte(p_compte, p_id, p_pages);
  v := prive.couverture(p_compte, p_id, pr);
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
    insert into public.catalogues(id, compte, tel, boutique, titre, pages, prix, statut, pages_ok, gratuit)
      values (p_id, p_compte, t, left(b, 80), p_titre, p_pages, pr,
              case when pr = 0 then 'gratuit' else 'a_payer' end, case when pr = 0 then p_pages else 0 end, pr = 0)
      returning * into c;
    if pr > 0 and v.id is not null then
      perform prive.couvrir(c.id, v.id);
      select * into c from public.catalogues where id = p_id;
    end if;
  elsif c.bloque then return json_build_object('err', 'bloque');
  elsif c.gratuit and p_pages > c.pages then
    return json_build_object('err', 'gratuit_fige', 'etat', prive.etat(c));
  elsif c.gratuit then
    update public.catalogues set titre = coalesce(p_titre, titre), maj_le = now() where id = p_id returning * into c;
  elsif c.statut = 'declare' and p_pages <= c.pages then
    update public.catalogues set titre = coalesce(p_titre, titre), maj_le = now() where id = p_id returning * into c;
  -- 1.50 : catalogue payé, dans les pages de sa formule : modification sans payer, il reste payé
  elsif (c.statut = 'paye' or (c.statut in ('a_payer', 'refuse') and c.montant_paye > 0)) and c.pages_ok > 0
        and prive.cat_fin(c) > now() and prive.prix(p_pages) <= prive.prix(c.pages_ok) then
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, pages_ok = greatest(pages_ok, p_pages),
      prix = 0, statut = 'paye', wave_ref = case when c.statut = 'paye' then wave_ref end, motif = case when c.statut = 'paye' then motif end,
      maj_le = now() where id = p_id returning * into c;
  -- 1.52 : la formule demandée est déjà payée pour cette période sur un autre catalogue : rien à payer
  elsif c.statut in ('paye', 'a_payer', 'refuse') and pr > 0 and v.id is not null then
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages where id = p_id;
    perform prive.couvrir(c.id, v.id);
    select * into c from public.catalogues where id = p_id;
  -- 1.50 (Paul, 18 déc. 17 h 33) : formule plus grande pendant sa durée : prix complet de la nouvelle formule.
  elsif c.statut = 'paye' and c.montant_paye > 0 and prive.cat_fin(c) > now() then
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, prix = pr, statut = 'a_payer',
      wave_ref = null, motif = null, maj_le = now() where id = p_id returning * into c;
  elsif c.statut in ('a_payer', 'refuse') and c.montant_paye > 0 and prive.cat_fin(c) > now() then
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, prix = pr, statut = 'a_payer',
      wave_ref = null, motif = null, maj_le = now() where id = p_id returning * into c;
  elsif p_pages <= c.pages_ok then
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, prix = 0, wave_ref = null, motif = case when test_formule is not null then motif end,
      statut = case when montant_paye > 0 or test_formule > 1 or couvert_par is not null then 'paye' else 'gratuit' end, maj_le = now() where id = p_id returning * into c;
  elsif c.statut = 'declare' then
    return json_build_object('err', 'en_attente', 'etat', prive.etat(c));
  else
    du := pr - c.montant_paye;
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, prix = greatest(du, 0),
      statut = case when du <= 0 then (case when c.montant_paye > 0 then 'paye' else 'gratuit' end) else 'a_payer' end,
      pages_ok = case when du <= 0 then p_pages else pages_ok end, wave_ref = null, motif = null, test_formule = null,
      gratuit = c.gratuit or (pr = 0 and c.montant_paye = 0), maj_le = now()
     where id = p_id returning * into c;
  end if;
  return prive.etat(c);
end $function$;

-- back office : ne pas encaisser une formule déjà payée pour la période (même catalogue ou un autre)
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
  garde := c.statut = 'paye' and c.paye_le is not null and prive.cat_fin(c) > now();
  -- 1.52 : la même formule déjà payée pour cette période ne s'encaisse pas une seconde fois
  if r > 0 and ((garde and prive.prix(c.pages_ok) = px) or (prive.couverture(c.compte, c.id, px)).id is not null) then
    raise exception 'deja_payee';
  end if;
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

-- réglage visible de l'appli (pour afficher « Déjà payée » sur la bonne formule) et du back office
create or replace function public.vg_catalogue_tarifs() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('tarifs', (select valeur::json from prive.reglages where cle = 'tarifs'),
                           'durees', (select valeur::json from prive.reglages where cle = 'durees'),
                           'couverture', coalesce((select valeur from prive.reglages where cle = 'couverture'), 'meme'))
$$;

-- correctif 1.51 : un catalogue de 1 à 3 pages payé comme la formule 2 (gratuit déjà pris) prend la durée de la
-- formule 2 (1 semaine), pas celle du gratuit (30 jours)
create or replace function prive.cat_duree_trg() returns trigger
language plpgsql set search_path = public as $$
declare a int; i int; t jsonb;
begin
  if new.formule is not null and (tg_op = 'INSERT' or new.formule is distinct from old.formule or new.paye_le is distinct from old.paye_le) then
    a := ((select valeur::jsonb from prive.reglages where cle = 'tarifs')->(new.formule - 1)->>0)::int;
    if new.statut = 'paye' and a is not null then new.pages_ok := greatest(new.pages_ok, a); end if;
    new.duree_jours := prive.duree_i(new.formule - 1); new.duree_fixe := false;
  elsif new.test_formule is not null and (tg_op = 'INSERT' or new.test_formule is distinct from old.test_formule) then
    new.duree_jours := prive.duree_i(new.test_formule - 1);
  elsif not new.duree_fixe and (tg_op = 'INSERT' or new.paye_le is distinct from old.paye_le) then
    t := (select valeur::jsonb from prive.reglages where cle = 'tarifs');
    i := prive.tranche(greatest(new.pages_ok, new.pages, 1));
    if not new.gratuit and coalesce((t->i->>1)::int, 0) = 0 and i + 1 < jsonb_array_length(t) then i := i + 1; end if;
    new.duree_jours := prive.duree_i(i);
  end if;
  return new;
end $$;
revoke all on function prive.cat_duree_trg() from public, anon, authenticated;

-- 1.52 b (appliquée aussi en ligne, migration vigie_1_52_b_couverture_source) : la couverture renvoie d'abord
-- au catalogue vraiment payé, pas à un catalogue lui-même couvert
create or replace function prive.couverture(p_compte uuid, p_id text, p_prix int)
returns public.catalogues language sql stable set search_path = public as $$
  select x.* from public.catalogues x
   where x.compte = p_compte and x.id is distinct from p_id and coalesce(p_prix, 0) > 0
     and x.statut = 'paye' and not x.gratuit and not x.bloque and x.test_formule is null
     and x.supprime_le is null and x.pages_effacees_le is null and x.pages_ok > 0
     and prive.cat_etat(x) = 'valable'
     and case when (select valeur from prive.reglages where cle = 'couverture') = 'inferieure'
              then prive.prix(x.pages_ok) >= p_prix else prive.prix(x.pages_ok) = p_prix end
   order by prive.cat_fin(x) desc, (x.couvert_par is null) desc, x.cree_le limit 1
$$;
