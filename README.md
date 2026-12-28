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
| `admin/` | back office de l'équipe VIGIE (connexion obligatoire) |
| `tutoriels/` | vidéos tutoriels |
| `pc/` | installeurs pour ordinateur Windows |
| `supabase/` | évolutions de la base de données |
| `fonts/`, `habillage/` | polices et dessins du catalogue |
| `apercu/` | essais non publiés, à ne pas utiliser |

## Version en ligne
- Application : **1.70.0** (28/12/2026), numéro officiel dans `version.json`
- Back office : **1.60.0** (24/12/2026), numéro officiel dans `admin/version.json`

Les données des commerçants sont chiffrées sur leur appareil avec leur code ; la synchronisation entre appareils passe par un serveur qui ne peut pas les lire. VIGIE ne fait aucune transaction en monnaie électronique.
