-- VIGIE 1.34 : un seul catalogue gratuit par boutique (choix de Paul, 13 déc. 2026, 2 h 03)
--  * Chaque compte vendeur peut créer UNE fois un catalogue gratuit (formule 1, 1 à 3 pages d'articles).
--  * Ensuite, chaque nouveau catalogue est payant, autant de fois qu'il veut. Un petit catalogue (1 à 3 pages)
--    coûte alors le prix de la première formule payante (2 000 F aujourd'hui).
--  * Le catalogue gratuit, une fois créé, ne se modifie plus (Paul, 2 h 07) : on peut le rouvrir et le partager,
--    mais « Modifier » en fait un nouveau catalogue, donc payant. Les catalogues payants gardent leur « Modifier ».
--  * La décision est prise ici, sur le serveur : un index unique interdit deux catalogues gratuits pour un compte.
--  * Comptes existants : leur plus ancien catalogue gratuit (1 page d'articles ou plus) devient leur catalogue
--    gratuit ; les autres catalogues gratuits déjà créés restent valables jusqu'à leur fin normale.
--    Les catalogues enregistrés d'avant la 1.25 (sans pages) ne comptent pas.

alter table public.catalogues add column if not exists gratuit boolean not null default false;

-- reprise : le plus ancien catalogue gratuit de chaque compte
update public.catalogues c set gratuit = true
 where c.id in (
   select distinct on (compte) id from public.catalogues
    where statut = 'gratuit' and pages >= 1 and montant_paye = 0 and test_formule is null
      and not exists (select 1 from public.catalogues g where g.compte = catalogues.compte and g.gratuit)
    order by compte, cree_le, id);

create unique index if not exists catalogues_un_gratuit on public.catalogues(compte) where gratuit;

-- prix d'un catalogue pour ce compte : la tranche gratuite seulement si le gratuit n'est pas pris par un autre catalogue
create or replace function prive.prix_compte(p_compte uuid, p_id text, p_pages int)
returns int language sql stable set search_path = public as $$
  select case
    when s.pr = 0 and exists (select 1 from public.catalogues x where x.compte = p_compte and x.gratuit and x.id <> p_id)
      then coalesce((select (t->>1)::int from jsonb_array_elements((select valeur::jsonb from prive.reglages where cle = 'tarifs')) t
                      where (t->>1)::int > 0 order by (t->>0)::int limit 1), s.pr)
    else s.pr end
  from (select prive.prix(p_pages) as pr) s
$$;

create or replace function public.vg_catalogue_devis(p_compte uuid, p_id text, p_pages integer, p_titre text)
 returns json language plpgsql security definer set search_path to 'public' as $function$
declare c public.catalogues; pr int; t text; b text; du int;
begin
  if p_id !~ '^[a-z0-9]{12}$' or p_pages is null or p_pages < 1 then return json_build_object('err', 'donnees'); end if;
  -- 1.34 : un seul devis à la fois par compte, pour que deux catalogues ne prennent pas le gratuit en même temps
  perform pg_advisory_xact_lock(hashtext('vigie_gratuit_' || p_compte::text));
  if prive.prix(p_pages) is null then return json_build_object('err', 'pages'); end if;
  pr := prive.prix_compte(p_compte, p_id, p_pages);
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
  elsif c.bloque then return json_build_object('err', 'bloque');
  -- 1.34 : le catalogue gratuit, une fois créé, ne change plus (choix de Paul) ; on peut seulement le rouvrir,
  -- avec moins de pages si des articles ont été supprimés depuis. « Modifier » en fait un nouveau catalogue, payant.
  elsif c.gratuit and p_pages > c.pages then
    return json_build_object('err', 'gratuit_fige', 'etat', prive.etat(c));
  elsif c.gratuit then
    -- rouvert tel quel : ses pages enregistrées ne bougent pas (un article supprimé puis remis ne le bloque pas)
    update public.catalogues set titre = coalesce(p_titre, titre), maj_le = now() where id = p_id returning * into c;
  elsif c.statut = 'declare' and p_pages <= c.pages then
    update public.catalogues set titre = coalesce(p_titre, titre), maj_le = now() where id = p_id returning * into c;
  elsif p_pages <= c.pages_ok then
    update public.catalogues set titre = coalesce(p_titre, titre), pages = p_pages, prix = 0, wave_ref = null, motif = case when test_formule is not null then motif end,
      statut = case when montant_paye > 0 or test_formule > 1 then 'paye' else 'gratuit' end, maj_le = now() where id = p_id returning * into c;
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

-- état d'un catalogue : on ajoute s'il est le catalogue gratuit, et si le gratuit est encore disponible pour ce compte
create or replace function prive.etat(c public.catalogues)
 returns json language sql stable set search_path to 'public' as $function$
  select json_build_object('id', c.id, 'serie', c.serie, 'titre', c.titre, 'pages', c.pages, 'pages_ok', c.pages_ok,
    'prix', c.prix, 'statut', c.statut, 'motif', c.motif, 'wave_ref', c.wave_ref,
    'wave', case when c.statut in ('a_payer', 'declare', 'refuse') then (select valeur from prive.reglages where cle = 'wave_numero') end,
    'tarifs', (select valeur::json from prive.reglages where cle = 'tarifs'),
    'validite', prive.cat_etat(c), 'fin', prive.cat_fin(c), 'suppr', prive.cat_suppr(c),
    'gratuit', c.gratuit,
    'gratuit_dispo', not exists (select 1 from public.catalogues x where x.compte = c.compte and x.gratuit and x.id <> c.id))
$function$;

-- 1.34 : un catalogue pas encore payé n'est jamais signé, même ses pages offertes (couverture, sommaire, fin).
-- Avant la 1.34, un catalogue de 1 à 3 pages était toujours gratuit ; maintenant il peut être payant, et ses
-- 4 images tiendraient dans les « pages offertes ». Les catalogues d'avant la 1.25 (sans pages) restent signables.
create or replace function public.vg_catalogue_signable(p_compte uuid, p_id text, p_total integer)
 returns boolean language sql stable security definer set search_path to 'public' as $function$
  select exists (select 1 from public.catalogues c where c.id = p_id and c.compte = p_compte and not c.bloque
                  and (c.pages_ok > 0 or c.pages = 0)
                  and p_total between 1 and c.pages_ok + 4 and prive.cat_etat(c) = 'valable')
$function$;

-- pour l'appli : le gratuit est-il encore disponible, et sinon quel catalogue l'a pris
create or replace function public.vg_gratuit_info(p_compte uuid)
returns json language sql stable security definer set search_path = public as $$
  select json_build_object('dispo', g.id is null, 'serie', g.serie)
    from (select 1) z left join lateral (select id, serie from public.catalogues where compte = p_compte and gratuit limit 1) g on true
$$;
revoke all on function public.vg_gratuit_info(uuid) from public, anon, authenticated;
revoke all on function prive.prix_compte(uuid, text, int) from public, anon, authenticated;
grant execute on function public.vg_gratuit_info(uuid) to service_role;
