<p align="center"><img src="Support/AppIcon-1024.png" width="128" alt="Icône de Solo"></p>

# Solo

**Une seule app, plusieurs outils** : installer des apps, simuler la position GPS, lire des QR codes, garder ses codes 2FA, nettoyer ses photos… Tout se passe **sur l'iPhone lui-même**, sans ordinateur et sans jailbreak.

Solo réunit **Sideload Local** et **GPS Local**. C'est la suite de Sideload Local : elle s'installe par-dessus et garde tes apps, tes comptes et tes réglages.

**[⬇️ Télécharger la dernière version](../../releases/latest)**

## Ce qu'il te faut

Les outils marchent tels quels. Pour le **Sideload** et le **GPS** :

| | |
|---|---|
| iPhone | iOS 17 ou plus récent, **Mode développeur** activé (Réglages › Confidentialité et sécurité › Mode développeur) |
| **Clash Mi** | Gratuit, sur l'[App Store](https://apps.apple.com/app/id6744321968). Ajoute un profil avec l'adresse `https://raw.githubusercontent.com/StikDebug/StikDebug/main/loopback.yaml` : il crée le tunnel `10.7.0.1` qui permet à l'app de parler à l'iPhone. L'usage en données mobiles est à l'essai. Si tu as déjà [LocalDevVPN](https://github.com/jkcoxson/LocalDevVPN), il marche aussi, en Wi‑Fi. |
| Fichier d'appairage | `GPSLocal-iPhone.plist`, le même pour le Sideload et le GPS. Il se crée **une seule fois** : dans l'app sur iOS 27 ou plus, sinon sur un Mac ou un PC avec [`gpslocal-pair`](https://github.com/y331z/gps-local#2-obtenir-le-fichier-gpslocal-iphoneplist). |
| Un identifiant Apple | Pour le Sideload. Gratuit suffit ; un compte secondaire est conseillé. Pas nécessaire avec un certificat importé. |
| [Sideloadly](https://sideloadly.io) ou AltStore | **Une seule fois**, pour installer Solo (l'IPA n'est pas signée). |

## Installation

**Tu as déjà Sideload Local** : Réglages › Mises à jour › Rechercher une mise à jour. L'app devient Solo, rien n'est perdu.

**Sinon** :

1. Télécharge **`SideloadLocal.ipa`** depuis la [dernière release](../../releases/latest).
2. Installe-la avec Sideloadly (ou AltStore), puis sur l'iPhone : Réglages › Général › VPN et gestion de l'appareil › fais confiance à ton identifiant Apple.
3. Dans les réglages de Solo (onglet Réglages) : **Relier cet iPhone avec un code** (iOS 27 ou plus), ou importe `GPSLocal-iPhone.plist`.
4. **Sideload › Compte** : connecte-toi avec ton identifiant Apple.
5. Allume **LocalDevVPN**.

L'écran **Pour commencer**, en haut du Store, te guide. Avec un certificat importé, les étapes 3 à 5 ne sont pas nécessaires pour installer des apps.

## Sideload

- **Ajouter une app** : bouton **+** dans l'onglet Apps, ou « Ouvrir avec Solo » depuis Fichiers ou Safari sur un fichier `.ipa`.
- **IPA sur l'iPhone** : les `.ipa` rangées dans Fichiers › Sur mon iPhone › **Solo** (et dans les dossiers que tu ajoutes, par ex. Téléchargements : **+** › « Chercher les IPA dans un dossier ») apparaissent dans l'onglet Apps avec deux boutons : **Installer** (ajoute l'app à « Mes apps » et l'installe) et **Signer** (crée l'IPA signée dans Fichiers › Sur mon iPhone › Solo › Signées, sans l'installer, à partager).
- **Apps déjà signées** : Solo détecte les apps déjà installées et signées sur l'iPhone (par Sideloadly, AltStore, un certificat…) et les ajoute à « Mes apps » avec la vraie date d'expiration de leur profil. Pour pouvoir les re-signer, ajoute leur IPA (touche longuement l'app › Ajouter l'IPA) ; si l'IPA est déjà dans Fichiers, elle est rattachée toute seule. La détection se fait à l'ouverture et en tirant la liste vers le bas (LocalDevVPN connecté).
- **Certificat importé** (Compte › Signature) : au lieu de l'identifiant Apple, signe avec ton propre certificat (`.p12` + mot de passe + profil `.mobileprovision`) : compte développeur payant, certificat d'entreprise… L'iPhone doit être dans le profil (sauf profil d'entreprise). Choisis la signature par défaut, ou app par app (touche longuement une app). Avec un profil générique (`*`), l'app garde son identifiant ; avec un profil explicite, elle prend celui du profil et ses extensions sont retirées.
- **Installer** puis, tous les 7 jours, **Re-signer**. L'IPA reste gardée dans l'app pour ça.
- **Mettre à jour Solo** : à l'ouverture, l'app regarde la dernière release de ce dépôt GitHub. S'il y a plus récent, une **bannière verte « Mise à jour disponible »** s'affiche en haut de « Mes apps ». Touche-la (ou les réglages de Solo › Mises à jour) : **Mettre à jour** télécharge la nouvelle version avec une barre d'avancée et un journal (erreurs comprises), puis **Redémarrer** l'installe par-dessus l'app sous le même identifiant. iOS ferme l'app : rouvre-la. Tu peux aussi ajouter une `SideloadLocal.ipa` avec **+**.
- **Re-signer Solo** : bouton dans l'onglet Apps. iOS ferme l'app pendant la mise à jour, c'est normal.
- **Re-signature automatique** (Réglages) : tes apps, puis Solo lui-même, sont re-signées toutes seules avant d'expirer. Voir ci-dessous.
- **Compte › Identifiants d'app** et **Compte › Certificats** : voir et gérer ce qu'Apple a enregistré sur ton compte. **Compte › Certificats importés** : tes certificats `.p12`.
- **Journal** (réglages de Solo) : tout ce que fait l'app, à partager en cas de problème. Il ne contient ni mot de passe ni jeton.

### Installer sans VPN

Avec un **certificat importé**, iOS vient chercher l'app signée directement dans l'iPhone : pas besoin de LocalDevVPN ni de Wi‑Fi. À la première installation, choisis :

| | Tout local | Rapide |
|---|---|---|
| À préparer | Un certificat à installer et à approuver, une seule fois | Rien |
| Ce qui sort de l'iPhone | Rien | Le nom, l'identifiant et la version de l'app, vus par le site `api.palera.in` (ou le tien) |

- Le certificat de « Tout local » est créé sur ton iPhone et ne vaut que pour `localhost`. Pour le retirer : Réglages › Général › VPN et gestion de l'appareil.
- Tu as un site chez Cloudflare Pages ? [`docs/serveur/functions/manifest.js`](docs/serveur/functions/manifest.js) remplace le site externe.
- iOS ne dit pas à Solo si l'app est bien installée : Solo te le demande.
- Mettre à jour ou re-signer **Solo lui-même**, la re-signature automatique, le GPS et JIT passent toujours par LocalDevVPN.
- Avec un **compte Apple gratuit**, utilise LocalDevVPN. « Essayer sans VPN » est proposé, mais iOS le refuse sans doute.

### Re-signature automatique

Dans **Sideload › Réglages › Re-signature automatique** :

- **Re-signer automatiquement** : activé par défaut.
- **Quand** : de la veille de l'expiration (par défaut) jusqu'à 6 jours avant.

La re-signature se lance :

1. **à l'ouverture de l'app**, si une app (ou Solo) arrive à échéance ;
2. **en arrière-plan**, quand iOS le permet (souvent la nuit, en charge) ;
3. **à heure fixe avec Raccourcis**, le plus fiable : app Raccourcis › Automatisation › **+** › Heure de la journée (ex. 4 h, tous les jours) › **Exécuter immédiatement** › action **« Re-signer les apps »** de Solo.

Les apps sont re-signées d'abord, Solo en dernier (iOS ferme l'app pendant sa propre mise à jour). Pour que ça marche sans toi, active **Connexion à la demande** dans LocalDevVPN. Si Apple redemande un code de validation, une notification te prévient : ouvre l'app et re-signe.

### Limites d'un compte Apple gratuit

| Limite | Ce que fait Solo |
|---|---|
| 3 apps installées à la fois | Message clair si l'iPhone refuse une 4e app. |
| 10 identifiants d'app créés par période de 7 jours | Quand il n'en reste plus, propose d'installer l'app sous un identifiant déjà créé. Supprimer un identifiant ne rend **pas** la place tout de suite. |
| 2 certificats | Demande lequel révoquer s'il faut en créer un nouveau. Révoquer un certificat empêche de s'ouvrir les apps signées avec lui (par exemple via Sideloadly). |
| Profils valables 7 jours | Bouton Re-signer, sans ordinateur. Ou importe un certificat payant (profil d'un an). |

## GPS

- **Changer la position** : garde le doigt sur la carte, cherche un lieu ou colle des coordonnées, puis **Démarrer**. **Arrêter** rend sa vraie position à l'iPhone.
- **Trajets** : à pied, à vélo ou en voiture, avec plusieurs étapes, en boucle ou en aller-retour. Import et export **GPX**.
- **Joystick**, favoris, positions récentes, et Siri : « Va à Maison avec Solo », « Arrête la simulation avec Solo ».
- Solo doit rester ouvert ou en arrière-plan : si l'app est fermée, iOS rétablit la vraie position. La re-signature automatique de Solo lui-même attend donc la fin de la simulation.
- **Tu viens de GPS Local ?** GPS › Réglages › **Reprendre mes lieux de GPS Local**, puis supprime l'ancienne app : ça libère une place sur les 3.

## Outils

Ils marchent partout, sans LocalDevVPN ni fichier d'appairage.

| | |
|---|---|
| **Codes QR** | Lire un code avec l'appareil photo ou dans une photo ; créer un QR code (texte, lien, Wi‑Fi). |
| **Codes 2FA** | Codes temporaires (TOTP) des sites, derrière Face ID. Gardés dans le trousseau de cet iPhone **uniquement** : garde les codes de secours de tes sites. |
| **Photos** | Retirer le lieu et les détails de prise de vue, changer le format (JPEG, HEIC, PNG) ou la taille, réunir des photos en PDF. |
| **Réseau** | Wi‑Fi ou données mobiles, adresses de l'iPhone, temps de réponse d'un serveur. |
| **iPhone** | Batterie, température, stockage, modèle, temps depuis le démarrage. |
| **Texte** | Compter, transformer, trier, Base64, liens, JSON, SHA‑256, mots de passe au hasard. |

## Confidentialité

- Les outils travaillent **sur l'iPhone** : photos, codes et textes ne sont envoyés nulle part.
- Le mot de passe de ton identifiant Apple est envoyé **uniquement à Apple** et gardé dans le **trousseau de l'iPhone** (jamais dans un fichier, jamais dans l'IPA).
- Un certificat importé (`.p12` et profil) reste dans l'app, protégé par iOS ; son mot de passe va dans le trousseau. Il n'est envoyé nulle part.
- Le serveur **anisette** (par défaut `https://ani.iloader.app`, modifiable dans Sideload › Réglages) fournit les identifiants de « machine » qu'Apple demande à la connexion. Il ne reçoit jamais ton mot de passe.
- `GPSLocal-iPhone.plist` contient une clé privée d'appairage : ne le partage avec personne.

## Problèmes fréquents

| Message | Solution |
|---|---|
| `Vérification de l'appairage …` | L'iPhone ne fait plus confiance au fichier d'appairage (réinitialisation, mise à jour, autre ordinateur). Branche l'iPhone au Mac/PC, touche **Se fier**, refais `GPSLocal-iPhone.plist` avec `gpslocal-pair` et réimporte-le. |
| `Wi‑Fi requis` / « Connexion impossible » | Connecte l'iPhone à un réseau Wi‑Fi, ou active Réglages › VPN › « Essayer sans Wi‑Fi » et allume Clash Mi. |
| `Tunnel Remote Pairing … délai dépassé` | LocalDevVPN n'est pas connecté, ou l'IP dans les réglages de Solo n'est pas `10.7.0.1`. |
| `-22406` / mot de passe refusé | Vérifie le mot de passe. Depuis la version 1.1, l'e-mail est automatiquement mis en minuscules (une majuscule faisait refuser le mot de passe). |
| `anisette` / `provision` | Le serveur anisette est bloqué (DNS chiffré, bloqueur, contrôle parental). Essaie un autre serveur dans Sideload › Réglages, par exemple `https://ani.sidestore.io`. |
| `503 Service Temporarily Unavailable` (gsa.apple.com) | Les serveurs d'Apple refusent momentanément. Depuis la 1.7, l'app réessaie toute seule (jusqu'à ~30 s) ; si ça persiste, réessaie quelques minutes plus tard. |
| `PermissionDenied` | Réglages › Confidentialité et sécurité › Réseau local : autorise Solo. |
| `Certificat .p12 : mot de passe incorrect` | Retape le mot de passe choisi à l'export du `.p12`. |
| `ce .p12 ne correspond pas au profil` | Le profil a été créé pour un autre certificat : télécharge le profil qui inclut ce certificat. |
| `cet iPhone (…) n'est pas dans le profil` | Ajoute l'UDID de l'iPhone sur le compte développeur, télécharge à nouveau le profil et réimporte le certificat. |

## Compiler depuis le code source

Prérequis : macOS avec Xcode, et [Rust](https://rustup.rs) avec la cible iOS :

```sh
rustup target add aarch64-apple-ios
./build.sh
```

L'IPA non signée sort dans `build/SideloadLocal.ipa` (le nom du fichier et l'identifiant `local.sideloadlocal.app` n'ont pas changé, pour que Solo s'installe par-dessus Sideload Local).

Tests, sans iPhone ni simulateur :

```sh
swift test                              # codes 2FA, QR, texte, trajets
cd core && cargo test --release --lib   # moteur
```

Structure :

- `core/` : le cœur en Rust (connexion Apple, signature, tunnel Remote Pairing, installation), exposé à l'app par une interface C (`core/include/sideload_core.h`). `sl-test` est une version en ligne de commande pour Mac (`cargo run --release --features cli --bin sl-test -- account|revoke|apps|install …`).
- `SideloadLocal/` : l'app SwiftUI. `Solo/` (écran principal), `GPS/`, `Tools/` (les outils), `Logic/` (logique sans interface, testée dans `Tests/`) ; le reste est le module Sideload et les réglages.
- `Vendor/pancakerestore/` : moteur App Store de [PancakeRestore](https://github.com/alishat0/PancakeRestore) (MIT), construit avec [ipatool](https://github.com/majd/ipatool) (MIT) et l'émulateur [Unicorn](https://github.com/unicorn-engine/unicorn) (**GPL-2.0**). Le code de Solo reste sous licence MIT, mais l'IPA complète, qui contient Unicorn, se distribue selon la GPL-2.0. Textes dans `Vendor/pancakerestore/Licenses/`.
- VPN loopback et connexion 4G : repris de [taney/locus](https://github.com/taney/Locus) (MIT), lui-même d'après [LocalDevVPN](https://github.com/jkcoxson/LocalDevVPN) / [StosVPN](https://github.com/SideStore/StosVPN).
- Telegram : [grammers](https://codeberg.org/Lonami/grammers) (MIT ou Apache-2.0).
- `Vendor/isideload/` : [isideload](https://github.com/nab138/isideload) (MIT), avec une connexion anisette plus robuste.

## Nouveautés

### 3.9.2

- VPN intégré : un compte Apple **gratuit** n'a pas droit à une extension VPN (Apple répond 403 à la signature). Solo le détecte et **arrête de l'essayer**, sans délai ni message répété ; il garde Clash Mi / LocalDevVPN. Le VPN intégré ne sert qu'aux certificats qui ont le droit réseau (compte payant, certificat importé).

### 3.9.1

- Le **VPN intégré** sert aussi à **installer, mettre à jour et re-signer** les apps (plus seulement le GPS) : Solo l'allume avant d'ouvrir le tunnel. En 4G, l'installation n'a plus besoin de Clash Mi si le VPN intégré fonctionne.
- Note : l'installation a besoin d'Internet (serveurs Apple) **en même temps** que le tunnel, donc le « blink » qui coupe la 4G ne s'applique qu'au GPS, pas à l'installation.

### 3.9.0

- **VPN intégré** : une extension `NEPacketTunnelProvider` ouvre le tunnel loopback (`10.7.0.1`) dans Solo, sans app VPN séparée. Il faut que la signature accorde le droit réseau (`packet-tunnel-provider`) — Solo l'active en best-effort sur l'App ID ; sinon il garde Clash Mi / LocalDevVPN.
- **Connexion 4G (sans Wi‑Fi)** : iOS interdit à une app de couper les données mobiles, donc un raccourci le fait. Il les coupe une seconde pendant que Solo ouvre le tunnel, puis les rallume. Réglages GPS › Connexion en 4G explique les actions du raccourci.

### 3.8.1

- Les apps des **canaux Telegram** rejoignent la ligne de leur app, avec les autres sources : le canal se choisit dans le menu **Source** de sa fiche.
- Solo reconnaît l'app grâce à la fiche écrite dans le message (identifiant, version, tweaks) ou, avec ton compte, en lisant l'intérieur de l'IPA sans la télécharger.

### 3.8.0

- **Canaux Telegram** : colle `t.me/nomducanal` (ou `@nomducanal`) dans Sources, et ses apps arrivent dans le Store.
  - **Sans connexion** : canaux publics avec un aperçu web. Les liens se téléchargent directement ; un fichier posté dans le canal s'ouvre dans Telegram, d'où on le partage vers Solo.
  - **Avec ton compte** (facultatif) : canaux privés compris, et téléchargement direct des fichiers. Il faut une clé gratuite de [my.telegram.org](https://my.telegram.org/apps). Solo ne fait que lire ; la session reste dans le trousseau de l'iPhone.

### 3.7.0

- **Une seule ligne par app**, toutes sources confondues. Sa fiche a trois menus : **tweak**, **source** et **version**. Chaque choix est une IPA complète publiée par la source ; pour ajouter un tweak à une IPA soi-même, voir « Modifier l'app ».
- « Mettre à jour » n'apparaît plus que pour le tweak et la source de l'app installée, et la bibliothèque indique son tweak.

### 3.6.0

- **Une seule ligne par app** dans le Store, avec sa dernière version. Les autres versions sont dans un menu de sa fiche.
- **Favoris** : une étoile dans la fiche de chaque app (ou un appui long sur sa ligne), et un bouton Favoris sur l'accueil.
- Recherche : les apps dont le nom correspond passent en premier.

### 3.5.2

- Restaurer : le catalogue et la recherche suivent le pays où se trouve l'iPhone (d'après son fuseau horaire), et plus la région choisie dans Réglages.

### 3.5.1

- Restaurer : le catalogue ne reste plus bloqué sur « Chargement… ».

### 3.5.0

- **Restaurer** : catalogue des apps gratuites les plus populaires du pays, dans les 25 catégories de l'App Store. La recherche par nom ou par lien reste en haut. La connexion au compte se fait en ouvrant une app.

### 3.4.3

- Signature : si la connexion à Apple se coupe (« tls handshake eof », fréquent en données mobiles), Solo réessaie jusqu'à 6 fois au lieu d'échouer.

### 3.4.2

- Connexion au compte Apple : depuis fin décembre 2026, Apple refuse la plupart des nouveaux appareils (erreur -29004) et les demandes sans nom d'app (-20970). Solo en essaie plusieurs, sur deux serveurs, et donne son nom. La première connexion peut prendre 2 minutes. Constats de [SideInstaller, par FrizzleM](https://github.com/FrizzleM/SideInstaller).
- Les erreurs de connexion sont écrites en clair.

### 3.4.1

- Corrigé : la 3.4.0 se fermait dès l'ouverture.
- Le Store ne bloque plus l'écran quand les sources contiennent beaucoup d'apps.

### 3.4.0

- **Restaurer** : remets une ancienne version d'une app de l'App Store, avec le compte Apple qui l'a déjà téléchargée. Le moteur vient de [PancakeRestore](https://github.com/alishat0/PancakeRestore). La connexion dépend des serveurs d'Apple et peut s'arrêter de marcher.
- **Plus simple** : Accueil, Bibliothèque et Réglages en bas ; Store, Sources et Restaurer sur l'accueil ; la recherche est la loupe en haut.
- **Réglages refaits** : l'essentiel sur un seul écran, le reste dans « Avancé ».

### 3.3.0

- **Solo s'ouvre directement sur le Store**, avec les apps de l'iPhone tout en haut et les dernières téléchargées. L'ancien accueil et ses favoris sont retirés.
- **GPS et les outils sont présentés comme des apps installées**, avec un bouton « Ouvrir ».
- **Bibliothèque** : une carte montre le compte ou le certificat utilisé et la prochaine re-signature automatique.
- **Un seul écran de réglages** : aspect, page de départ, icône des pages d'apps (pile 3D, halo, reflet…) et six nouvelles couleurs.
- Un lien copié est proposé en haut du Store.

### 3.2.1

- **Ajouter un lien est direct** : colle l'adresse d'un site ou d'une source (Store › Sources, ou Bibliothèque › +), ses apps arrivent dans le Store.
- La liste d'une source montre la description et les tweaks de chaque app.
- Corrigé : actualiser le Store pouvait le vider et annoncer toutes les sources injoignables.

### 3.2.0

- **Nouvelle interface du Sideload** : un Store avec les catégories en onglets, les apps à la une et les nouveautés ; tes sources sont juste à côté du titre.
- En bas : **Découvrir**, **Bibliothèque** (tes apps) et la **recherche**. Le compte et les réglages sont en haut de la bibliothèque.
- **Colle l'adresse d'un site** (+ › Ajouter depuis un lien) : Solo y cherche les `.ipa`, les sources AltStore, les dépôts GitHub et les boutons « Ajouter à AltStore / Feather… », puis affiche chaque app avec son icône, son nom, sa version et sa description.
- **Tweaks injectés** : lus directement dans l'IPA, sans la télécharger (environ 300 Ko), si le serveur le permet.
- Les icônes du Store ne clignotent plus en changeant de catégorie.

### 3.1.3

- **Essai sans Wi‑Fi avec Clash Mi** : le Sideload et le GPS ne sont plus bloqués en données mobiles. Réglages › VPN › « Essayer sans Wi‑Fi » permet de revenir à « Wi‑Fi requis ».
- « Pour commencer » explique comment installer Clash Mi, LocalDevVPN n'étant plus sur l'App Store.
- Ouvrir un outil est immédiat : l'écran ne se remet plus à l'échelle et la carte du GPS s'ouvre au bon endroit.
- Interface plus fluide pendant les installations et dans la liste des apps.

### 3.1.2

- **Vraies icônes** pour Sideload, GPS et chaque outil, comme sur l'écran d'accueil de l'iPhone.
- **Outils favoris** tout en haut de l'accueil : touche longuement un outil › Ajouter aux favoris, ou « Choisir des favoris » pour les ranger.

### 3.1.1

- **Relier l'iPhone sans ordinateur, avec un code** (iOS 27 ou plus) : Solo apparaît comme un ordinateur dans Réglages › Confidentialité et sécurité › Mode développeur, et affiche le code à taper dans la Dynamic Island et sur l'écran verrouillé.

### 3.1.0

- **Installer sans VPN**, même en données mobiles, pour les apps signées avec un certificat importé. iOS demande une confirmation à chaque installation.
- **Deux façons au choix**, changeables dans Sideload › Réglages › Serveur d'installation : **tout local** (rien ne sort de l'iPhone, avec un certificat à installer une fois) ou **rapide** (rien à préparer ; un site externe voit le nom, l'identifiant et la version de l'app, jamais l'app).
- **Compte Apple gratuit** : LocalDevVPN reste la méthode normale. « Essayer sans VPN » est dans le menu de chaque app, mais iOS le refuse sans doute.
- **Pour commencer** : un écran avec seulement les étapes utiles, cochées au fur et à mesure.
- **Autres versions** (Mises à jour) : installe la version de Solo de ton choix.

### 3.0.0

**Sideload Local devient Solo** : une seule app, avec un accueil pour choisir ce que tu veux ouvrir. Nouveau nom, nouvelle icône ; tes apps, comptes et réglages sont gardés.

- **GPS intégré** : tout GPS Local est dans Solo, avec le même fichier d'appairage. GPS › Réglages › **Reprendre mes lieux de GPS Local** copie tes favoris et tes positions récentes depuis l'ancienne app.
- **Six nouveaux outils** : codes QR, codes 2FA, photos (sans le lieu, autre format, PDF), réseau, état de l'iPhone, texte et mots de passe.
- **Accueil** : l'état de tes apps et de la position simulée, visible tout de suite. Tu peux choisir de démarrer directement sur un outil (réglages de Solo › Ouvrir au lancement).
- **Réglages réunis** : appairage, connexion, apparence, mises à jour et sauvegarde sont en haut à droite de l'accueil.
- **Siri et Raccourcis** : « Ouvre GPS avec Solo », « Va à Maison avec Solo », « Arrête la simulation avec Solo ».
- **Correction** : Solo ne se re-signe plus tout seul pendant une position simulée, ce qui l'aurait arrêtée.

### 2.0.2

- **9 sources de plus** : Provenance, Manic EMU, Geode (mods pour Geometry Dash), iSH, iTorrent, LiveContainer, StikDebug, Aidoku et Feather.
- **Fiche d'une app** : développeur, version, iOS minimum (compatible ou non avec l'iPhone), jailbreak et taille.
- **Correction** : dans le Store, toucher une app renvoyait en haut de la page au lieu d'ouvrir sa fiche.

### 2.0.1

- **Store** : des sources officielles sont déjà là (AltStore, SideStore, SideStore Team Picks, UTM, DolphiniOS) ; le bouton **+** en ajoute d'autres. Une source supprimée ne revient pas.

### 2.0.0

- **Store** : à la une, nouveautés, catégories, captures d'écran et recherche dans toutes tes sources à la fois.
- **Téléchargements** : file d'attente, pause, reprise, et iOS continue même app fermée. L'app arrive dans Mes apps, sans s'installer toute seule.
- **Tout mettre à jour** et **Tout re-signer**, avec l'avancée globale.
- **Modifier une app avant de la signer** : nom, icône, identifiant, iOS minimum, et tweaks `.dylib` / `.deb` (IPA déchiffrée obligatoire ; ElleKit se télécharge en un geste).
- **Dupliquer** une app (chaque copie compte dans la limite de 3 apps d'un compte gratuit).
- **Sauvegarde de Sideload Local** (apps, sources, réglages) vers Fichiers ou iCloud Drive. Les mots de passe, certificats et le fichier d'appairage n'y sont jamais.
- **Données d'une app** : sauvegarde et restauration (signature de développement, non chiffré).
- **JIT** pour les émulateurs. Sur iOS 26 et plus, il ne marche pas avec toutes les apps ni tous les iPhone.
- **Widget** des jours restants et **Dynamic Island** pendant une installation.

### 1.9.11

- **Fichier d'appairage sans ordinateur** (iOS 27 ou plus) : Réglages › **Créer le fichier sur cet iPhone**, puis Réglages d'iOS › Confidentialité et sécurité › Mode développeur, et choisis « Sideload Local ». Le fichier est enregistré tout seul et marche aussi dans GPS Local (bouton **Partager**). `gpslocal-pair` et l'import restent disponibles.

### 1.9.10

- Écran « État de la connexion » : les lignes reprennent une taille normale (titre à gauche, état à droite).

### 1.9.9

- **LocalDevVPN ne marche qu'en Wi‑Fi** (allumer le Wi‑Fi sans réseau ne suffit pas). Sideload Local suit maintenant l'état du réseau :
  - **en Wi‑Fi**, tout marche ;
  - **en données mobiles**, ce qui parle à l'iPhone (installer, re-signer, mettre à jour Sideload Local, détecter les apps) affiche « Connexion impossible : Wi‑Fi requis » avec un bouton **Réglages Wi‑Fi** ; une installation demandée est mise **en attente** et part toute seule dès que le Wi‑Fi revient ; la re-signature automatique attend aussi, sans erreur ni notification ;
  - ce qui ne parle qu'à Internet marche aussi en 4G : signer en IPA, sources, mises à jour des apps, comptes, certificats.
- **Réglages › VPN** : Wi‑Fi, données mobiles, Internet, ce qui marche en 4G, les installations en attente, et un test de la connexion à l'iPhone.
- Bannière orange en haut de l'onglet Apps quand l'iPhone n'est pas en Wi‑Fi.

### 1.9.8

- Connexion à l'iPhone refusée un instant (« Connection refused » sur 10.7.0.1:49152) : Sideload Local réessaie pendant environ 20 secondes au lieu de 3 ; dans les journaux, le port répond de nouveau 10 à 20 secondes plus tard.
- Certificat importé : quand le préfixe d'identifiant d'app du profil diffère de l'équipe (anciens comptes), l'app recevait un mauvais identifiant et iOS refusait l'installation (`0xe8008015`). Corrigé.
- Le conseil affiché pour `0xe8008015` parlait à tort du serveur anisette ; il explique maintenant le vrai problème (profil, appareil ou certificat).

### 1.9.7

- Sideload Local ne se connecte plus à l'iPhone tout seul à l'ouverture : depuis la 1.8, il détectait les apps signées à chaque lancement, avec le même fichier d'appairage que GPS Local, ce qui pouvait couper la simulation de position. La détection reste disponible avec le bouton « Détecter » et en tirant la liste vers le bas.
- La recherche de ports ajoutée en 1.9.3 est retirée : elle pouvait déranger LocalDevVPN (même problème que dans GPS Local 1.3.1 et 1.3.2). Un port qu'elle aurait retenu est oublié.

### 1.9.6

- Installer, signer et re-signer les apps remarche en **données mobiles** (la 1.9.5 les bloquait à tort sans Wi‑Fi).
- Seule la **mise à jour de Sideload Local lui-même** demande le Wi‑Fi, avec un message clair ; sa re-signature automatique attend le Wi‑Fi.

### 1.9.5

- LocalDevVPN ne marche qu'en Wi‑Fi : sans Wi‑Fi, Sideload Local le dit tout de suite au lieu de chercher le port de l'iPhone pendant 20 secondes. La re-signature automatique attend le Wi‑Fi, sans erreur ni notification.

### 1.9.4

- Moins d'essais à refaire : si l'iPhone refuse la connexion un instant (LocalDevVPN qui vient de s'allumer), l'app réessaie seule 3 fois ; si Apple refuse la session développeur (-22411 « This action cannot be completed at this time »), elle se reconnecte et recommence toute seule.

### 1.9.3

- Connexion à l'iPhone sans Wi‑Fi (données mobiles) : si le port de l'iPhone a changé, Sideload Local le retrouve à travers le tunnel LocalDevVPN et le garde.
- Message plus clair quand LocalDevVPN marche mais que l'iPhone ne répond pas.

### 1.9.2

- Notes de version courtes à l'ouverture, après chaque mise à jour (nouveautés, et corrections s'il y en a).

### 1.9.1

- **Ajouter un lien ou une source n'installe plus rien.** Une barre de progression s'affiche (au moins 1,2 s, le temps que le clavier se range), puis une fenêtre montre l'**icône**, le **nom**, la **version** et le **développeur** de l'app, avec **Annuler** ou **Ajouter aux apps**. L'app rejoint « Mes apps » sans être signée ni installée : tu l'installes quand tu veux depuis son détail.
- Pareil pour une source AltStore (nom, nombre d'apps, développeur → **Ajouter la source**) et pour « Obtenir » dans une source.

### 1.9

- **Liste « Mes apps » épurée** : icône, nom, version et temps restant (« 6 jours »). Touche une app (flèche à droite) pour tout le reste : installer, re-signer, versions, source, signature, retirer de l'iPhone, ajouter l'IPA.
- **Moins de texte** : les explications de chaque section sont derrière un petit bouton **ⓘ**. Le journal n'est plus dans l'onglet Apps (il reste dans Réglages).
- **« Signé avec »** (Compte, et dans le détail de chaque app) : un écran avec tes comptes Apple et tes certificats importés, leur temps restant et s'ils sont **révoqués ou non** (vérification auprès d'Apple).
- **Langue** (Réglages) : français ou anglais, ou la langue de l'iPhone.

### 1.8

- **Mises à jour des apps** : donne une source à une app (lien GitHub ou source AltStore / SideStore). Une bannière verte « Nouvelle version de GPS Local : 1.3 → 1.4 » s'affiche dans Apps et dans le nouvel onglet **Sources**, avec **Mettre à jour** ou **Ignorer cette version**.
- **Jamais de retour en arrière tout seul** : seule une version plus récente sur tous ses numéros est proposée (« 7.5.1-9.2.2 » → « 7.6.0-9.2.2 » oui, « 7.6.0-9.1.0 » non). Avant d'installer, l'IPA téléchargée est vérifiée : même app, pas plus ancienne, **même mod** (mêmes fichiers de tweak).
- **Toutes les versions** : touche une app pour voir toutes les versions de sa source et installer celle que tu veux, même plus ancienne (après confirmation). **Revenir à la version précédente** : l'IPA d'avant est gardée.
- **Recherche automatique de source** pour les apps sans source : dans tes sources AltStore et la liste `sources.json` du dépôt (par identifiant d'app), puis sur GitHub (par nom). Toujours à confirmer.
- **Ajouter depuis un lien** (bouton +) : dépôt GitHub, lien direct vers une `.ipa` ou source AltStore. L'onglet **Sources** permet de parcourir une source AltStore et d'installer ses apps.
- Un dépôt qui ne publie que des `.deb` est signalé : un `.deb` est un tweak pour iPhone jailbreaké, pas une app ; il faut une IPA où le tweak est déjà injecté.
- **Plusieurs comptes Apple** (Compte) : passe de l'un à l'autre d'un geste. Chaque app est re-signée avec son compte. Quand un compte n'a plus d'identifiant d'app (0 sur 10), la fenêtre propose d'utiliser un autre compte, ou Sideload Local bascule tout seul (réglage).
- **Limite de 3 apps** : le compteur « n/3 » est affiché, et si l'iPhone refuse une 4e app, Sideload Local propose d'en retirer une de l'iPhone (son IPA est gardée) puis installe la nouvelle. **Retirer de l'iPhone** dans le détail de chaque app.
- **Apparence** (Réglages) : thème clair / sombre / système, 8 couleurs, effet **Liquid Glass** (iOS 26) activable, animations réduites, et **8 icônes d'app** au choix.
- **Serveur anisette** : liste de serveurs avec test du temps de réponse, ou serveur personnalisé.
- Plus rapide : icônes gardées en mémoire, journal lu par la fin seulement.

### 1.7

- **Certificats importés** : signe avec ton propre certificat (`.p12` + mot de passe + `.mobileprovision`) au lieu de l'identifiant Apple, par défaut ou app par app. Vérification à l'import (mot de passe, certificat du profil, iPhone dans le profil, expiration). Re-signature automatique selon l'expiration du profil.
- **IPA sur l'iPhone** : les `.ipa` de Fichiers › Sur mon iPhone › Sideload Local (et des dossiers ajoutés) s'affichent dans l'onglet Apps avec **Installer** et **Signer** (IPA signée enregistrée dans Fichiers, à partager).
- **Apps déjà signées** : détection des apps installées et signées sur l'iPhone (Sideloadly, AltStore, certificat…), ajoutées à « Mes apps » avec l'expiration de leur profil et leur icône.
- Correction : re-signer (ou remplacer) une app installée sous un identifiant emprunté à une autre app la ré-installait comme une deuxième app (nouvel identifiant consommé, données perdues) dès qu'il restait des identifiants libres. Elle garde maintenant son identifiant.
- Correction : une erreur 503 passagère des serveurs d'Apple (« Failed to get xcode token », « Service Temporarily Unavailable ») faisait échouer la connexion, les identifiants d'app ou l'installation. L'app réessaie maintenant automatiquement, avec une attente croissante (2, 4, 8, 15 s), et affiche un message clair si Apple reste indisponible.
- Réglages › **Mises à jour** est maintenant une ligne avec une flèche (comme Journal) : on voit qu'on peut la toucher pour ouvrir l'écran et rechercher une mise à jour.
- Un message s'affiche quand on lance une installation alors qu'une autre est en cours (avant : rien ne se passait).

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

Solo n'est ni affilié à Apple ni approuvé par Apple.
