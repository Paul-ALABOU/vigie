-- =====================================================================
-- VIGIE 1.25 : partie B, à lancer quand tous les appareils sont en 1.25.
-- Coupe l'ancienne connexion directe numéro + code : le mot de passe Supabase de chaque
-- boutique devient un secret aléatoire que personne ne connaît. La connexion passe alors
-- uniquement par la fonction « compte » (blocage après 5 erreurs, empreinte ou clé de secours).
-- Avant : Authentication > Sign In / Providers > désactiver « Allow new users to sign up ».
-- =====================================================================
update auth.users
set encrypted_password = extensions.crypt(encode(extensions.gen_random_bytes(32),'hex'), extensions.gen_salt('bf'))
where email ~ '^t\d{8,15}@comptes\.vigie\.app$'
  and id in (select compte from prive.acces);
