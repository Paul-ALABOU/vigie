-- VIGIE 1.66 : réveil de la fonction « catalogue » (pg_cron + pg_net, gratuits, déjà en place depuis la 1.59).
-- À lancer APRÈS la migration 1.66 et la fonction « catalogue » v10. Chaque minute, et seulement s'il y a quelque chose à faire :
-- retirer d'internet les pages d'un catalogue fermé, les rendre à la réouverture, constater une mise en ligne, effacer un catalogue supprimé.
create or replace function prive.acces_reveil() returns void language plpgsql security definer set search_path to 'public' as $$
begin
  perform prive.push_expires();   -- « Votre catalogue a expiré » (envoyé par la fonction « notif », comme les autres messages)
  if not exists (select 1 from prive.acces_a_faire())
     and not exists (select 1 from public.catalogues k where k.pages_effacees_le is null and prive.cat_etat(k) = 'supprime') then return; end if;
  perform net.http_post(
    url := 'https://efuflqmlyeyfuwxzpcpq.supabase.co/functions/v1/catalogue',
    body := jsonb_build_object('action', 'acces'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-vigie-auto', (select secret from prive.push_auto_cle where id = 1)),
    timeout_milliseconds := 60000);
end $$;
revoke all on function prive.acces_reveil() from public, anon, authenticated, service_role;
select cron.schedule('vigie-catalogues-acces', '* * * * *', 'select prive.acces_reveil()');
