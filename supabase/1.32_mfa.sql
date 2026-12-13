-- =====================================================================
-- VIGIE 1.32 : deuxième étape obligatoire au back office (code d'une appli d'authentification).
-- À lancer seulement quand le chef d'agence a activé son code (sinon plus personne n'entre au back office).
-- Une session ouverte avec le seul lien e-mail (aal1) n'a plus aucun droit d'administration.
-- Secours : si le téléphone du code est perdu, effacer son facteur dans auth.mfa_factors (éditeur SQL Supabase).
-- =====================================================================
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(auth.jwt() ->> 'aal', '') = 'aal2' and exists (select 1 from public.admins where id = auth.uid())
$$;
create or replace function public.admin_niveau()
returns integer language sql stable security definer set search_path = public as $$
  select case when coalesce(auth.jwt() ->> 'aal', '') <> 'aal2' then 0 else
    coalesce((select case role when 'chef' then 3 when 'manager' then 2 when 'agent' then 1 end
              from public.admins where id = auth.uid()), 0) end
$$;
