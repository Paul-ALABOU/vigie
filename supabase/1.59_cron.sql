-- VIGIE 1.59 : réveils automatiques (pg_cron + pg_net, gratuits, dans Supabase). Heures en UTC = heure d'Abidjan.
create extension if not exists pg_net;
create extension if not exists pg_cron;
-- chaque minute : seulement s'il y a un message prêt (et pas la nuit), on réveille la fonction « notif »
create or replace function prive.push_reveil() returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if prive.push_nuit(now()) then return; end if;
  if not exists (select 1 from prive.push_auto where etat = 'attente' and pas_avant <= now()) then return; end if;
  perform net.http_post(
    url := 'https://efuflqmlyeyfuwxzpcpq.supabase.co/functions/v1/notif',
    body := jsonb_build_object('action', 'auto'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-vigie-auto', (select secret from prive.push_auto_cle where id = 1)),
    timeout_milliseconds := 30000);
end $$;
revoke all on function prive.push_reveil() from public, anon, authenticated, service_role;
select cron.schedule('vigie-push-reveil', '* * * * *', 'select prive.push_reveil()');
select cron.schedule('vigie-push-jour', '0 9 * * *', 'select prive.push_planifier_jour()');
select cron.schedule('vigie-push-bilan', '0 18 * * 0', 'select prive.push_planifier_bilan()');
