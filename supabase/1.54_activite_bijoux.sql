-- VIGIE 1.54 : type de boutique « Bijoux et accessoires » (code 'bijoux'), demande de Paul du 19 déc.
-- Appliqué sur la base le 19 déc. 2026 avant la publication de l'appli 1.54.0.
alter table public.comptes drop constraint if exists comptes_activite_ck;
alter table public.comptes add constraint comptes_activite_ck check (activite is null or activite in
  ('vetements', 'cosmetiques', 'bijoux', 'divers', 'restaurant', 'coiffure_h', 'coiffure_f',
   'couture_h', 'couture_f', 'couture_mixte', 'services'));
