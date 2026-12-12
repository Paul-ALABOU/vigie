-- VIGIE 1.27 : mise en page du catalogue (1, 2 ou 4 photos par page), choisie par le vendeur et figée pour chaque catalogue.
-- Le prix reste celui des pages d'articles (prive.prix). Les catalogues d'avant la 1.27 sont en 4 photos par page.
alter table public.catalogues add column if not exists disposition smallint;
update public.catalogues set disposition = 4 where disposition is null;
alter table public.catalogues alter column disposition set default 4;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'catalogues_disposition_ck') then
    alter table public.catalogues add constraint catalogues_disposition_ck check (disposition in (1, 2, 4));
  end if;
end $$;

-- Devis avec mise en page : un catalogue existant garde la sienne (err « disposition » sinon).
create or replace function public.vg_catalogue_devis(p_compte uuid, p_id text, p_pages int, p_titre text, p_disposition int)
returns json language plpgsql security definer set search_path = public as $$
declare d smallint; o uuid; neuf boolean; r json;
begin
  if p_disposition is null or p_disposition not in (1, 2, 4) or p_id is null or p_id !~ '^[a-z0-9]{12}$' then
    return json_build_object('err', 'donnees');
  end if;
  perform pg_advisory_xact_lock(hashtext('vigie_cat_' || p_id));
  select disposition, compte into d, o from public.catalogues where id = p_id;
  neuf := not found;
  if not neuf and o <> p_compte then return json_build_object('err', 'identifiant'); end if;
  if not neuf and d is not null and d <> p_disposition then
    return json_build_object('err', 'disposition', 'etat',
      (select (prive.etat(c)::jsonb || jsonb_build_object('disposition', c.disposition))::json
         from public.catalogues c where c.id = p_id and c.compte = p_compte));
  end if;
  r := public.vg_catalogue_devis(p_compte, p_id, p_pages, p_titre);   -- contrôles du propriétaire, prix et limites
  if r->>'err' is not null then return r; end if;
  if neuf or d is null then
    update public.catalogues set disposition = p_disposition where id = p_id and compte = p_compte;
  end if;
  return (r::jsonb || jsonb_build_object('disposition', p_disposition))::json;
end $$;
revoke all on function public.vg_catalogue_devis(uuid, text, int, text, int) from public, anon, authenticated;
grant execute on function public.vg_catalogue_devis(uuid, text, int, text, int) to service_role;
