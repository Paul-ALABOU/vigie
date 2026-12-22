-- VIGIE 1.60 : comptes Testeur abonnés d'office (Paul, 22 déc. 13 h 56 : « pour les comptes testeur, c'est un oui tacite »).
-- Le téléphone exige quand même un « Autoriser » (règle d'Android et de l'iPhone) : l'appli le demande dès l'ouverture,
-- sans carte « Plus tard ». vigie_push_prefs dit maintenant à l'appli si la boutique est un compte Testeur.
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
  return json_build_object('commandes', r.commandes, 'fins', r.fins, 'gratuit', r.gratuit, 'bilan', r.bilan, 'conseils', r.conseils,
    'testeur', exists (select 1 from prive.statuts s where s.compte = me and s.statut = 'testeur')
            or exists (select 1 from prive.comptes_test t where t.compte = me));
end $$;
revoke all on function public.vigie_push_prefs(jsonb) from public, anon, authenticated, service_role;
grant execute on function public.vigie_push_prefs(jsonb) to authenticated;
