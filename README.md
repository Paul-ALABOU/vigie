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
1.10.4 (03/12/2026) : catalogue daté et référencé, statistiques des catalogues, livre numérique en ligne, corrections de sécurité.

Les données des commerçants restent sur leur appareil : VIGIE n'a pas de serveur et ne fait aucune transaction en monnaie électronique.
