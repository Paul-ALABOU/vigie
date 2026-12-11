# VIGIE

Application de gestion commerciale (ventes, stocks, dépenses, clients) et de **catalogue de produits** pour les commerçants et PME de Côte d'Ivoire.

- Ouvrir l'application : https://paul-alabou.github.io/vigie/ puis « Installer »
- Page d'installation à envoyer : https://paul-alabou.github.io/vigie/installer/
- Exemple de livre numérique : https://paul-alabou.github.io/vigie/livre/?demo

## Contenu du dépôt
| Fichier | Rôle |
|---|---|
| `index.html` | l'application (un seul fichier, fonctionne hors connexion) |
| `sw.js` | moteur hors ligne ; changer `VERSION` déclenche la mise à jour chez les utilisateurs |
| `manifest.webmanifest`, `icons/` | installation sur téléphone et PC |
| `installer/` | page d'aide à l'installation |
| `livre/` | lecteur du livre numérique (catalogue qui se feuillette) |
| `livre/bloques.json` | catalogues retirés après signalement |

## Version
1.19.2 (11/12/2026) : la synchronisation ne peut plus effacer les photos du catalogue (un appareil qui a les photos les renvoie), connexion rapide (photos du catalogue chargées en arrière-plan), en-tête sur une ligne ; page d'accueil blanche (Se reconnecter ou Créer un compte), page de connexion (numéro de téléphone + code personnel) et bouton Déconnexion ; un numéro = une seule boutique, la même sur téléphone et ordinateur.

Les données des commerçants sont chiffrées sur leur appareil avec leur code ; la synchronisation entre appareils passe par un serveur qui ne peut pas les lire. VIGIE ne fait aucune transaction en monnaie électronique.
