-- VIGIE 1.28 : formules du catalogue
--  * Gratuit de 1 à 3 pages d'articles ; 4 à 8 pages, 2 000 F ; 9 à 15 pages, 3 000 F ;
--    16 pages et plus, 5 000 F (choix de Paul, 12 déc. 2026, gratuit ramené à 3 pages à 20 h 50).
--  * Plus de plafond à 20 pages : plafond technique 120 pages d'articles (un catalogue garde 120 articles au plus).
--  * Le chef d'agence peut régler des tranches jusqu'à 120 pages au back office.
--  * Les catalogues déjà débloqués gardent leurs pages : seul un nouveau devis suit les nouveaux tarifs.

update prive.reglages set valeur = '[[3,0],[8,2000],[15,3000],[120,5000]]' where cle = 'tarifs';
insert into prive.reglages values ('tarifs', '[[3,0],[8,2000],[15,3000],[120,5000]]') on conflict do nothing;

create or replace function public.admin_tarifs(p_tarifs jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare e jsonb; prev int := 0; n int := 0;
begin
  perform public.admin_exiger(case when p_tarifs is null then 1 else 3 end);
  if p_tarifs is not null then
    if jsonb_typeof(p_tarifs) <> 'array' or jsonb_array_length(p_tarifs) not between 1 and 8 then raise exception 'tarifs'; end if;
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
end $$;
revoke all on function public.admin_tarifs(jsonb) from public, anon;
grant execute on function public.admin_tarifs(jsonb) to authenticated;
