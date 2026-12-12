-- VIGIE 1.26 : premier appareil d'une boutique créée avant la 1.25.
-- Ces boutiques n'ont ni appareil reconnu, ni clé de secours, ni empreinte : elles ne pouvaient se confirmer
-- sur aucun appareil (seul un code de déblocage les ouvrait), donc « Nouvelle clé », « Vérifier » et les empreintes
-- échouaient. La fonction « compte » 1.26 appelle vg_premier_appareil après un numéro + code JUSTES :
-- si la boutique n'a encore aucun appareil, aucune clé et aucune empreinte, cet appareil devient le premier
-- appareil reconnu (une seule fois, comme avant la 1.25) et reçoit la première clé de secours.
-- Ensuite, tout nouvel appareil demande la clé ou l'empreinte. Sans danger à relancer.
-- À passer AVANT de déployer la fonction « compte » 1.26.
create or replace function public.vg_premier_appareil(p_compte uuid, p_nom text)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare a prive.acces%rowtype; j text;
begin
  select * into a from prive.acces where compte = p_compte for update;   -- verrou : un seul premier appareil
  if not found or a.secours is not null then return null; end if;
  if exists (select 1 from prive.appareils where compte = p_compte) then return null; end if;
  if exists (select 1 from prive.empreintes where compte = p_compte) then return null; end if;
  j := encode(gen_random_bytes(32),'hex');
  insert into prive.appareils(compte, jeton, nom) values (p_compte, encode(digest(j,'sha256'),'hex'), left(coalesce(p_nom,''), 60));
  return j;
end $$;
revoke all on function public.vg_premier_appareil(uuid,text) from public, anon, authenticated;
grant execute on function public.vg_premier_appareil(uuid,text) to service_role;
