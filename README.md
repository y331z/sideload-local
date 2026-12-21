<p align="center"><img src="Support/AppIcon-1024.png" width="128" alt="Icône Sideload Local"></p>

# Sideload Local

Installe des IPA sur ton iPhone **depuis l'iPhone lui-même**, sans ordinateur et sans jailbreak.

Sideload Local signe l'IPA avec ton identifiant Apple, comme Sideloadly ou AltStore, puis l'installe à travers le tunnel local de LocalDevVPN. Il re-signe aussi tes apps (et lui-même) tous les 7 jours, toujours sans ordinateur.

**[⬇️ Télécharger la dernière version](../../releases/latest)**

## Ce qu'il te faut

| | |
|---|---|
| iPhone | iOS 17 ou plus récent (testé sur iOS 27.3), **Mode développeur** activé (Réglages › Confidentialité et sécurité › Mode développeur) |
| **LocalDevVPN** | Gratuit sur l'App Store ([code source](https://github.com/jkcoxson/LocalDevVPN)). Il crée le tunnel `10.7.0.1` qui permet à l'app de parler à l'iPhone. |
| `GPSLocal-iPhone.plist` | Le fichier d'appairage, le même que pour [GPS Local](https://github.com/OOO0OOOOOOOOO0OOOOOOOOOO0/gps-local#2-obtenir-le-fichier-gpslocal-iphoneplist). Il se crée **une seule fois** sur un Mac ou un PC avec `gpslocal-pair`. |
| Un identifiant Apple | Gratuit suffit. Un compte secondaire est conseillé. |
| [Sideloadly](https://sideloadly.io) ou AltStore | **Une seule fois**, pour installer Sideload Local lui-même (l'IPA n'est pas signée). |

## Installation

1. Télécharge **`SideloadLocal.ipa`** depuis la [dernière release](../../releases/latest).
2. Installe-la avec Sideloadly (ou AltStore), puis sur l'iPhone : Réglages › Général › VPN et gestion de l'appareil › fais confiance à ton identifiant Apple.
3. Dans Sideload Local, onglet **Réglages** : importe `GPSLocal-iPhone.plist`.
4. Onglet **Compte** : connecte-toi avec ton identifiant Apple (code de validation à deux facteurs si demandé).
5. Allume **LocalDevVPN**.

## Utilisation

- **Ajouter une app** : bouton **+** dans l'onglet Apps, ou « Ouvrir avec Sideload Local » depuis Fichiers ou Safari sur un fichier `.ipa`.
- **Installer** puis, tous les 7 jours, **Re-signer**. L'IPA reste gardée dans l'app pour ça.
- **Mettre à jour Sideload Local** : à l'ouverture, l'app regarde la dernière release de ce dépôt GitHub. S'il y a plus récent, une **bannière verte « Mise à jour disponible »** s'affiche en haut de « Mes apps ». Touche-la (ou Réglages › Mises à jour) : **Mettre à jour** télécharge la nouvelle version avec une barre d'avancée et un journal (erreurs comprises), puis **Redémarrer** l'installe par-dessus l'app sous le même identifiant. iOS ferme l'app : rouvre-la. Tu peux aussi ajouter une `SideloadLocal.ipa` avec **+**.
- **Re-signer Sideload Local** : bouton dans l'onglet Apps. iOS ferme l'app pendant la mise à jour, c'est normal.
- **Re-signature automatique** (Réglages) : tes apps, puis Sideload Local lui-même, sont re-signées toutes seules avant d'expirer. Voir ci-dessous.
- **Compte › Identifiants d'app** et **Compte › Certificats** : voir et gérer ce qu'Apple a enregistré sur ton compte.
- **Journal** (Compte ou Réglages) : tout ce que fait l'app, à partager en cas de problème. Il ne contient ni mot de passe ni jeton.

## Re-signature automatique

Dans **Réglages › Re-signature automatique** :

- **Re-signer automatiquement** : activé par défaut.
- **Quand** : de la veille de l'expiration (par défaut) jusqu'à 6 jours avant.

La re-signature se lance :

1. **à l'ouverture de l'app**, si une app (ou Sideload Local) arrive à échéance ;
2. **en arrière-plan**, quand iOS le permet (souvent la nuit, en charge) ;
3. **à heure fixe avec Raccourcis**, le plus fiable : app Raccourcis › Automatisation › **+** › Heure de la journée (ex. 4 h, tous les jours) › **Exécuter immédiatement** › action **« Re-signer les apps »** de Sideload Local.

Les apps sont re-signées d'abord, Sideload Local en dernier (iOS ferme l'app pendant sa propre mise à jour). Pour que ça marche sans toi, active **Connexion à la demande** dans LocalDevVPN. Si Apple redemande un code de validation, une notification te prévient : ouvre l'app et re-signe.

## Limites d'un compte Apple gratuit

| Limite | Ce que fait Sideload Local |
|---|---|
| 3 apps installées à la fois | Message clair si l'iPhone refuse une 4e app. |
| 10 identifiants d'app créés par période de 7 jours | Quand il n'en reste plus, propose d'installer l'app sous un identifiant déjà créé. Supprimer un identifiant ne rend **pas** la place tout de suite. |
| 2 certificats | Demande lequel révoquer s'il faut en créer un nouveau. Révoquer un certificat empêche de s'ouvrir les apps signées avec lui (par exemple via Sideloadly). |
| Profils valables 7 jours | Bouton Re-signer, sans ordinateur. |

## Confidentialité

- Le mot de passe de ton identifiant Apple est envoyé **uniquement à Apple** et gardé dans le **trousseau de l'iPhone** (jamais dans un fichier, jamais dans l'IPA).
- Le serveur **anisette** (par défaut `https://ani.iloader.app`, modifiable dans Réglages) fournit les identifiants de « machine » qu'Apple demande à la connexion. Il ne reçoit jamais ton mot de passe.
- `GPSLocal-iPhone.plist` contient une clé privée d'appairage : ne le partage avec personne.

## Problèmes fréquents

| Message | Solution |
|---|---|
| `Vérification de l'appairage …` | L'iPhone ne fait plus confiance au fichier d'appairage (réinitialisation, mise à jour, autre ordinateur). Branche l'iPhone au Mac/PC, touche **Se fier**, refais `GPSLocal-iPhone.plist` avec `gpslocal-pair` et réimporte-le. |
| `Tunnel Remote Pairing … délai dépassé` | LocalDevVPN n'est pas connecté, ou l'IP dans Réglages n'est pas `10.7.0.1`. |
| `-22406` / mot de passe refusé | Vérifie le mot de passe. Depuis la version 1.1, l'e-mail est automatiquement mis en minuscules (une majuscule faisait refuser le mot de passe). |
| `anisette` / `provision` | Le serveur anisette est bloqué (DNS chiffré, bloqueur, contrôle parental). Essaie un autre serveur dans Réglages, par exemple `https://ani.sidestore.io`. |
| `PermissionDenied` | Réglages › Confidentialité et sécurité › Réseau local : autorise Sideload Local. |

## Compiler depuis le code source

Prérequis : macOS avec Xcode, et [Rust](https://rustup.rs) avec la cible iOS :

```sh
rustup target add aarch64-apple-ios
./build.sh
```

L'IPA non signée sort dans `build/SideloadLocal.ipa`.

Structure :

- `core/` : le cœur en Rust (connexion Apple, signature, tunnel Remote Pairing, installation), exposé à l'app par une interface C (`core/include/sideload_core.h`). `sl-test` est une version en ligne de commande pour Mac (`cargo run --release --features cli --bin sl-test -- account|revoke|apps|install …`).
- `SideloadLocal/` : l'app SwiftUI.
- `Vendor/isideload/` : [isideload](https://github.com/nab138/isideload) (MIT), avec une connexion anisette plus robuste.

## Nouveautés

### 1.6

- Ajouter une IPA d'une app déjà dans la liste ouvre une fenêtre : **Remplacer** (la nouvelle version s'installe par-dessus, sous le même identifiant, données gardées), **Garder les deux** ou **Annuler**.

### 1.5

- Bannière verte « Mise à jour disponible » en haut de « Mes apps ».
- Écran Mises à jour : « Rechercher une mise à jour » (« Tu as déjà la dernière version » ou « Mise à jour disponible »), téléchargement avec barre d'avancée, journal des étapes et des erreurs, bouton **Redémarrer** pour appliquer.
- Crédits dans Réglages.

### 1.4

- Mises à jour depuis GitHub, comme Cydia : fenêtre « Mise à jour disponible » à l'ouverture, téléchargement et installation directement sur l'iPhone.
- Réglages › Mises à jour : version installée, recherche manuelle.
- Sécurité : l'IPA téléchargée n'est installée que si c'est bien Sideload Local.

### 1.3.1

- Mettre à jour Sideload Local depuis lui-même est sûr : ajoute la nouvelle IPA avec **+**, l'app s'installe par-dessus elle-même sous son identifiant actuel. Plus de deuxième copie, pas de nouvel identifiant consommé, pas de question à répondre. iOS ferme l'app à la fin : c'est normal, rouvre-la.
- La re-signature automatique ne traite plus une IPA de Sideload Local comme une app ordinaire (elle se re-signe toujours en dernier).

### 1.3

- Les icônes des apps s'affichent à côté de leur nom dans « Mes apps ».
- Le vrai nom de l'app (lu dans l'IPA) remplace le nom du fichier à l'ajout.

### 1.2

- Re-signature automatique des apps et de Sideload Local lui-même, avec délai réglable (de la veille à 6 jours avant l'expiration).
- Action Raccourcis « Re-signer les apps » pour une automatisation à heure fixe.
- Re-signature en arrière-plan quand iOS le permet, notifications en cas de réussite ou de problème.

### 1.1

- L'identifiant Apple est mis en minuscules et sans espaces : une majuscule faisait refuser le mot de passe (`-22406`).
- Re-signer une app installée sous un identifiant emprunté reprend cet identifiant sans redemander, et ne consomme plus de nouvel identifiant.
- « Re-signer Sideload Local » garde son identifiant actuel au lieu d'en recréer un.
- La date d'expiration de Sideload Local est lue dans son profil (elle est exacte même après une installation par Sideloadly).
- Message clair quand l'iPhone ne reconnaît plus le fichier d'appairage, avec la marche à suivre.
- Le changement de serveur anisette s'applique tout de suite, sans relancer l'app.
- On peut mettre un nom (ex. `iPhone.local`) à la place de l'IP ; les espaces en trop sont ignorés.
- La copie de travail de l'IPA est supprimée même en cas d'échec ; les IPA ouvertes depuis d'autres apps ne restent plus en double.
- On ne peut plus supprimer une app pendant son installation.
- Compilation possible sur un disque sensible à la casse (chemin `Vendor/` corrigé), script `build.sh`.

### 1.0

- Première version.

## Licence

MIT. Voir [LICENSE](LICENSE). isideload est sous licence MIT ([Vendor/isideload/LICENSE](Vendor/isideload/LICENSE)).

Sideload Local n'est ni affilié à Apple ni approuvé par Apple.
