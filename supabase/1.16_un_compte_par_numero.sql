-- VIGIE 1.16 : un numéro de téléphone = un seul compte.
-- À exécuter dans Supabase > SQL Editor.
-- Les connexions utilisent déjà une adresse tirée du numéro (unique dans Supabase Auth).
-- Ce fichier ajoute la même règle sur la fiche des comptes.

-- 1. Vérifier qu'aucun numéro n'a deux fiches (doit renvoyer 0 ligne)
select tel, count(*) as nb from public.comptes group by tel having count(*) > 1;

-- 2. Interdire deux fiches pour un même numéro
create unique index if not exists comptes_tel_unique on public.comptes (tel);
