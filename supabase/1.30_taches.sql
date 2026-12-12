-- VIGIE 1.30 : demandes au service client et rubrique « Tâches » du back office
-- Le client choisit l'objet de sa demande dans l'appli : la demande est enregistrée ici (numéro SC-…),
-- puis WhatsApp s'ouvre avec un message prérempli qui reprend ce numéro.
-- Un message tapé directement dans WhatsApp n'arrive pas ici (WhatsApp ne le transmet pas).
-- Niveaux : tout membre de l'équipe voit les demandes ; il peut prendre une demande libre,
-- et ne modifie une demande prise que s'il l'a prise lui-même ou s'il est d'un niveau au-dessus de celui qui l'a prise.

create sequence if not exists prive.demandes_num;

create table if not exists prive.demandes (
  id bigint primary key default nextval('prive.demandes_num'),
  ref text not null unique,
  compte uuid not null,
  rubrique text not null check (rubrique in ('acces','numero','catalogue','paiement','technique','autre')),
  message text not null check (char_length(message) between 3 and 600),
  statut text not null default 'a_faire' check (statut in ('a_faire','en_cours','fait')),
  cree_le timestamptz not null default now(),
  pris_par uuid,
  pris_role text,
  maj_le timestamptz not null default now(),
  reponse text check (reponse is null or char_length(reponse) <= 300)
);
create index if not exists demandes_compte on prive.demandes(compte, cree_le desc);
create index if not exists demandes_statut on prive.demandes(statut, cree_le desc);
revoke all on prive.demandes from public, anon, authenticated;
revoke all on sequence prive.demandes_num from public, anon, authenticated;

-- 1. L'appli (par la fonction serveur, compte vérifié par sa session)
create or replace function public.vg_demande_creer(p_compte uuid, p_rubrique text, p_message text)
returns json language plpgsql security definer set search_path = public as $$
declare m text := btrim(regexp_replace(coalesce(p_message, ''), '[[:cntrl:]]+', ' ', 'g'));
        a prive.acces%rowtype; n bigint; r text; w text; b text;
begin
  select * into a from prive.acces where compte = p_compte;
  if not found then return json_build_object('err', 'compte'); end if;
  if p_rubrique not in ('acces','numero','catalogue','paiement','technique','autre') then return json_build_object('err', 'rubrique'); end if;
  if char_length(m) < 3 then return json_build_object('err', 'court'); end if;
  m := left(m, 600);
  if (select count(*) from prive.demandes where compte = p_compte and statut <> 'fait') >= 3 then
    return json_build_object('err', 'ouvertes');
  end if;
  if (select count(*) from prive.demandes where compte = p_compte and cree_le > now() - interval '1 day') >= 10 then
    return json_build_object('err', 'limite');
  end if;
  n := nextval('prive.demandes_num');
  r := 'SC-' || lpad(n::text, 6, '0');
  insert into prive.demandes(id, ref, compte, rubrique, message) values (n, r, p_compte, p_rubrique, m);
  select valeur into w from prive.reglages where cle = 'whatsapp_verif';
  select boutique into b from public.comptes where id = p_compte;
  return json_build_object('ref', r, 'whatsapp', w, 'serie', a.serie, 'boutique', b);
end $$;

create or replace function public.vg_demandes(p_compte uuid)
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('ref', ref, 'rubrique', rubrique, 'statut', statut, 'le', cree_le,
           'maj', maj_le, 'reponse', reponse) order by cree_le desc), '[]'::json)
    from (select * from prive.demandes where compte = p_compte order by cree_le desc limit 20) d
$$;

-- 2. Le back office
create or replace function public.admin_demandes(p_statut text default null)
returns table(ref text, rubrique text, message text, statut text, cree_le timestamptz, maj_le timestamptz, reponse text,
              boutique text, client text, tel text, verifie boolean, pris_par text, pris_niveau int, modifiable boolean)
language plpgsql stable security definer set search_path = public as $$
declare n int := public.admin_niveau();
begin
  perform public.admin_exiger(1);
  return query select d.ref, d.rubrique, d.message, d.statut, d.cree_le, d.maj_le, d.reponse,
      co.boutique, a.serie, a.tel, a.tel_verifie, coalesce(m.nom, u.email::text),
      public.vg_niveau_role(d.pris_role),
      (d.pris_par is null or d.pris_par = auth.uid() or public.vg_niveau_role(d.pris_role) < n)
    from prive.demandes d left join prive.acces a on a.compte = d.compte left join public.comptes co on co.id = d.compte
      left join public.admins m on m.id = d.pris_par left join auth.users u on u.id = d.pris_par
    where (p_statut is null and (d.statut <> 'fait' or d.maj_le > now() - interval '7 days')) or d.statut = p_statut
    order by (d.statut = 'a_faire') desc, (d.statut = 'en_cours') desc, d.cree_le desc limit 300;
end $$;

create or replace function public.admin_demande_maj(p_ref text, p_statut text, p_reponse text default null)
returns json language plpgsql security definer set search_path = public as $$
declare d prive.demandes; n int := public.admin_niveau(); rep text := nullif(btrim(coalesce(p_reponse, '')), '');
begin
  perform public.admin_exiger(1);
  if p_statut not in ('a_faire','en_cours','fait') then raise exception 'statut'; end if;
  select * into d from prive.demandes where ref = upper(btrim(p_ref)) for update;
  if not found then raise exception 'demande'; end if;
  if d.pris_par is not null and d.pris_par <> auth.uid() and public.vg_niveau_role(d.pris_role) >= n then
    raise exception 'niveau' using errcode = '42501';
  end if;
  update prive.demandes set statut = p_statut,
      pris_par = case when p_statut = 'a_faire' then null else auth.uid() end,
      pris_role = case when p_statut = 'a_faire' then null else public.admin_role() end,
      reponse = coalesce(left(rep, 300), reponse), maj_le = now()
    where id = d.id returning * into d;
  perform public.admin_noter('demande_' || p_statut, d.ref || ' · ' || d.rubrique);
  return json_build_object('ref', d.ref, 'statut', d.statut);
end $$;

-- compteurs pour le menu (une seule lecture)
create or replace function public.admin_taches_compte()
returns json language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_exiger(1);
  return json_build_object(
    'ouverture', (select count(*) from prive.verifs v join prive.acces a on a.compte = v.compte where not a.tel_verifie),
    'paiements', (select count(*) from public.catalogues where statut = 'declare'),
    'demandes', (select coalesce(json_object_agg(rubrique, n), '{}'::json)
                   from (select rubrique, count(*) n from prive.demandes where statut = 'a_faire' group by rubrique) x),
    'en_cours', (select count(*) from prive.demandes where statut = 'en_cours'));
end $$;

revoke execute on function public.vg_demande_creer(uuid, text, text), public.vg_demandes(uuid) from public, anon, authenticated;
grant execute on function public.vg_demande_creer(uuid, text, text), public.vg_demandes(uuid) to service_role;
revoke execute on function public.admin_demandes(text), public.admin_demande_maj(text, text, text), public.admin_taches_compte() from public, anon;
grant execute on function public.admin_demandes(text), public.admin_demande_maj(text, text, text), public.admin_taches_compte() to authenticated;
