import SwiftUI

/// Notes de version, courtes, affichées après une mise à jour de Solo.
/// À compléter à chaque version : nouveautés, et corrections seulement s'il y en a.
struct ReleaseNote: Identifiable {
    var id: String { version }
    let version: String
    let new: [String]
    let fixes: [String]
}

enum ReleaseNotes {
    static let all: [ReleaseNote] = [
        ReleaseNote(version: "3.9.2",
                    new: [],
                    fixes: ["VPN intégré : si ton compte Apple ne l'autorise pas (compte gratuit), Solo arrête de l'essayer — plus de délai ni de messages répétés. Clash Mi reste utilisé normalement."]),
        ReleaseNote(version: "3.9.1",
                    new: ["Installer et re-signer en 4G avec le VPN intégré, comme le GPS : plus besoin de Clash Mi si le VPN intégré marche chez toi."],
                    fixes: []),
        ReleaseNote(version: "3.9.0",
                    new: ["VPN intégré : Solo peut ouvrir le tunnel sans Clash Mi (si la signature accorde le droit réseau).",
                          "Connexion 4G : avec un raccourci, change ta position en données mobiles, sans Wi‑Fi."],
                    fixes: []),
        ReleaseNote(version: "3.8.1",
                    new: ["Les apps des canaux Telegram rejoignent la ligne de leur app : choisis Telegram dans le menu Source de sa fiche.",
                          "Icône, version et tweaks des fichiers Telegram."],
                    fixes: []),
        ReleaseNote(version: "3.8.0",
                    new: ["Canaux Telegram : colle t.me/nomducanal dans Sources, ses apps arrivent dans le Store.",
                          "Connexion à Telegram, facultative : canaux privés et téléchargement direct des fichiers."],
                    fixes: []),
        ReleaseNote(version: "3.7.0",
                    new: ["Une seule ligne par app, toutes sources confondues. Dans sa fiche, choisis le tweak, la source et la version.",
                          "La bibliothèque indique le tweak de chaque app."],
                    fixes: ["« Mettre à jour » n'apparaît plus que pour le tweak et la source que tu as vraiment."]),
        ReleaseNote(version: "3.6.0",
                    new: ["Une seule ligne par app dans le Store, avec sa dernière version. Choisis une autre version dans le menu de sa fiche.",
                          "Favoris : touche l'étoile d'une app, et retrouve-la avec le bouton Favoris de l'accueil."],
                    fixes: ["Recherche : les apps dont le nom correspond passent en premier."]),
        ReleaseNote(version: "3.5.2",
                    new: [],
                    fixes: ["Restaurer : le catalogue suit le pays où tu es, et plus la région réglée dans l'iPhone."]),
        ReleaseNote(version: "3.5.1",
                    new: [],
                    fixes: ["Restaurer : le catalogue ne reste plus bloqué sur « Chargement… »."]),
        ReleaseNote(version: "3.5.0",
                    new: ["Restaurer : un catalogue des apps les plus populaires de ton pays, rangées dans les catégories de l'App Store. La recherche est toujours en haut."],
                    fixes: []),
        ReleaseNote(version: "3.4.3",
                    new: [],
                    fixes: ["Signature : si la connexion à Apple se coupe, Solo réessaie tout seul au lieu d'échouer."]),
        ReleaseNote(version: "3.4.2",
                    new: [],
                    fixes: ["Connexion au compte Apple : Solo passe les nouveaux refus d'Apple (erreurs -29004 et -20970). La première connexion peut prendre 2 minutes.",
                            "Les erreurs de connexion sont écrites en clair."]),
        ReleaseNote(version: "3.4.1",
                    new: [],
                    fixes: ["Solo ne se ferme plus dès l'ouverture.",
                            "Le Store ne bloque plus l'écran quand tes sources contiennent beaucoup d'apps."]),
        ReleaseNote(version: "3.4.0",
                    new: ["Restaurer : remets une ancienne version d'une app de l'App Store que tu possèdes déjà, avec ton compte Apple.",
                          "Plus simple : Accueil, Bibliothèque et Réglages en bas ; Store, Sources et Restaurer sur l'accueil ; la recherche est la loupe en haut.",
                          "Réglages refaits : l'essentiel sur un seul écran, le reste dans « Avancé »."],
                    fixes: []),
        ReleaseNote(version: "3.3.0",
                    new: ["Solo s'ouvre directement sur le Store, avec les apps de ton iPhone tout en haut. L'ancien accueil et ses favoris sont retirés.",
                          "GPS et les outils apparaissent comme des apps installées : touche « Ouvrir ».",
                          "Bibliothèque : une carte montre ton compte ou ton certificat et la prochaine re-signature.",
                          "Un seul écran de réglages : aspect, page de départ, icône des pages d'apps et nouvelles couleurs.",
                          "Lien copié ? Solo te propose de l'ajouter au Store."],
                    fixes: []),
        ReleaseNote(version: "3.2.1",
                    new: ["Ajouter un lien est direct : colle l'adresse d'un site ou d'une source, ses apps arrivent dans le Store.",
                          "Store › Sources : la liste d'une source montre la description et les tweaks de chaque app."],
                    fixes: ["Actualiser le Store ne le vide plus : une source qui ne répond pas garde ses apps."]),
        ReleaseNote(version: "3.2.0",
                    new: ["Nouvelle interface du Sideload : un Store avec les catégories en onglets, les apps à la une et les nouveautés.",
                          "En bas : Découvrir, Bibliothèque (tes apps) et la recherche. Le compte et les réglages sont en haut de la bibliothèque.",
                          "Tes sources sont dans le Store, à côté du titre.",
                          "Colle l'adresse d'un site : Solo y trouve toutes les apps, les sources et les dépôts, avec l'icône, la description et la version.",
                          "Les tweaks injectés dans une app sont affichés avant de la télécharger."],
                    fixes: ["Les icônes du Store ne clignotent plus en changeant de catégorie."]),
        ReleaseNote(version: "3.1.3",
                    new: ["Essai sans Wi‑Fi avec le VPN Clash Mi : Sideload et GPS ne sont plus bloqués en données mobiles. Pour revenir à « Wi‑Fi requis » : Réglages › État de la connexion.",
                          "« Pour commencer » explique comment installer Clash Mi, à la place de LocalDevVPN."],
                    fixes: ["Ouvrir un outil depuis l'accueil est immédiat : l'écran ne se remet plus à l'échelle, et la carte du GPS s'ouvre déjà au bon endroit.",
                            "Interface plus fluide pendant les installations et dans la liste des apps."]),
        ReleaseNote(version: "3.1.2",
                    new: ["De vraies icônes d'app pour Sideload, GPS et chaque outil.",
                          "Outils favoris tout en haut de l'accueil : touche longuement un outil, ou « Choisir des favoris »."],
                    fixes: []),
        ReleaseNote(version: "3.1.1",
                    new: ["Relier l'iPhone sans ordinateur : Solo affiche un code dans la Dynamic Island, à taper dans Réglages (iOS 27 ou plus)."],
                    fixes: []),
        ReleaseNote(version: "3.1.0",
                    new: ["Installer sans VPN, même en données mobiles, pour les apps signées avec un certificat importé.",
                          "Deux façons au choix : tout local (rien ne sort de l'iPhone) ou rapide (un site externe voit le nom de l'app, jamais l'app).",
                          "Avec un compte Apple gratuit, « Essayer sans VPN » est dans le menu de chaque app. LocalDevVPN reste la méthode normale.",
                          "« Pour commencer » : seulement les étapes utiles, cochées au fur et à mesure.",
                          "Mises à jour › Autres versions : installe la version de Solo de ton choix."],
                    fixes: []),
        ReleaseNote(version: "3.0.0",
                    new: ["Sideload Local devient Solo : une seule app, avec un accueil pour choisir ce que tu veux ouvrir.",
                          "GPS Local est intégré, avec le même fichier d'appairage. Tu peux reprendre tes lieux depuis l'ancienne app (GPS › Réglages).",
                          "Six nouveaux outils : codes QR, codes 2FA, photos sans le lieu et en PDF, réseau, état de l'iPhone, texte et mots de passe.",
                          "Les réglages communs sont réunis en haut à droite de l'accueil.",
                          "Siri et Raccourcis : « Ouvre GPS avec Solo », « Va à Maison avec Solo »."],
                    fixes: ["Solo ne se re-signe plus tout seul pendant une position simulée, ce qui l'aurait arrêtée."]),
        ReleaseNote(version: "2.0.2",
                    new: ["9 sources de plus : Provenance, Manic EMU, Geode, iSH, iTorrent, LiveContainer, StikDebug, Aidoku et Feather.",
                          "Fiche d'une app : développeur, version, iOS minimum, jailbreak et taille."],
                    fixes: ["Store : toucher une app renvoyait en haut de la page au lieu d'ouvrir sa fiche."]),
        ReleaseNote(version: "2.0.1",
                    new: ["Sources officielles déjà installées (AltStore, SideStore, UTM, DolphiniOS), et un bouton + pour en ajouter."],
                    fixes: []),
        ReleaseNote(version: "2.0.0",
                    new: ["Un vrai Store : à la une, nouveautés, catégories, captures d'écran et recherche dans toutes tes sources.",
                          "Téléchargements avec file d'attente, pause et reprise, même app fermée.",
                          "« Tout mettre à jour » et « Tout re-signer », avec l'avancée globale.",
                          "Modifier une app avant de la signer : nom, icône, identifiant, iOS minimum, tweaks (.dylib, .deb).",
                          "Dupliquer une app.",
                          "Sauvegarder et restaurer Sideload Local, et les données de tes apps.",
                          "Ouvrir une app avec JIT (émulateurs).",
                          "Widget des jours restants, et avancée dans la Dynamic Island."],
                    fixes: []),
        ReleaseNote(version: "1.9.11",
                    new: ["Créer le fichier d'appairage directement sur l'iPhone, sans ordinateur (iOS 27 ou plus) : Réglages › Créer le fichier sur cet iPhone."],
                    fixes: []),
        ReleaseNote(version: "1.9.10",
                    new: [],
                    fixes: ["Écran État de la connexion : les lignes reprennent une taille normale."]),
        ReleaseNote(version: "1.9.9",
                    new: ["Détection du Wi‑Fi : sans Wi‑Fi, fenêtre « Connexion impossible » avec un bouton Réglages Wi‑Fi.",
                          "Les installations faites en données mobiles attendent le Wi‑Fi, puis partent toutes seules.",
                          "Écran Réglages › État de la connexion : ce qui marche en 4G, ce qui attend le Wi‑Fi, test de la connexion."],
                    fixes: ["Plus de 20 secondes d'essais inutiles sans Wi‑Fi."]),
        ReleaseNote(version: "1.9.8",
                    new: [],
                    fixes: ["Connexion à l'iPhone refusée un instant : l'app réessaie pendant environ 20 s au lieu de 3.",
                            "Certificat importé dont le préfixe d'app diffère de l'équipe : mauvais identifiant d'app, installation refusée (0xe8008015).",
                            "Le conseil affiché pour cette erreur parlait à tort du serveur anisette."]),
        ReleaseNote(version: "1.9.7",
                    new: [],
                    fixes: ["Sideload Local ne se connecte plus à l'iPhone tout seul à l'ouverture (ça pouvait couper GPS Local).",
                            "La recherche de ports, qui pouvait déranger LocalDevVPN, est retirée."]),
        ReleaseNote(version: "1.9.6",
                    new: [],
                    fixes: ["Installer et signer les apps remarche en données mobiles.",
                            "Seule la mise à jour de Sideload Local lui-même demande le Wi‑Fi, avec un message clair."]),
        ReleaseNote(version: "1.9.5",
                    new: [],
                    fixes: ["Sans Wi‑Fi : message clair tout de suite (LocalDevVPN ne marche qu'en Wi‑Fi), plus de longue recherche de port.",
                            "La re-signature automatique attend le Wi‑Fi au lieu d'échouer."]),
        ReleaseNote(version: "1.9.4",
                    new: [],
                    fixes: ["Moins d'essais à refaire : l'app réessaie seule la connexion à l'iPhone et la session Apple (-22411)."]),
        ReleaseNote(version: "1.9.3",
                    new: [],
                    fixes: ["Connexion à l'iPhone sans Wi‑Fi : si le port a changé, il est retrouvé à travers le tunnel.",
                            "Message plus clair quand LocalDevVPN marche mais que l'iPhone ne répond pas."]),
        ReleaseNote(version: "1.9.2",
                    new: ["Notes de version après chaque mise à jour."],
                    fixes: []),
        ReleaseNote(version: "1.9.1",
                    new: ["Ajouter un lien ou une source n'installe plus rien : aperçu, puis « Ajouter aux apps »."],
                    fixes: []),
        ReleaseNote(version: "1.9",
                    new: ["Liste des apps épurée (version et temps restant).",
                          "Explications derrière les boutons ⓘ.",
                          "Écran « Signé avec » : comptes, certificats, révocation.",
                          "Choix de la langue (français, anglais)."],
                    fixes: []),
        ReleaseNote(version: "1.8",
                    new: ["Mises à jour des apps depuis GitHub ou une source AltStore.",
                          "Toutes les versions et retour en arrière.",
                          "Plusieurs comptes Apple.",
                          "Gestion de la limite de 3 apps.",
                          "Thèmes, couleurs et icônes de l'app."],
                    fixes: []),
        ReleaseNote(version: "1.7",
                    new: ["Certificats importés (.p12).",
                          "IPA de l'iPhone : Installer ou Signer.",
                          "Détection des apps déjà signées."],
                    fixes: ["Erreur 503 d'Apple à la connexion.",
                            "Re-signer une app sous un identifiant emprunté créait une deuxième app."]),
    ]

    /// Notes des versions installées entre `old` (exclue) et `new` (incluse), la plus récente d'abord.
    static func between(_ old: String, and new: String) -> [ReleaseNote] {
        all.filter { AppModel.isNewer($0.version, than: old) && !AppModel.isNewer($0.version, than: new) }
    }
}

/// Mise à jour qui vient d'être installée : de `from` à `to`.
struct WhatsNew: Identifiable {
    var id: String { to }
    let from: String
    let to: String
    let notes: [ReleaseNote]
}

/// Fenêtre « Mise à jour installée », au premier lancement d'une nouvelle version.
struct WhatsNewView: View {
    let info: WhatsNew
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        AppIconView(url: Bundle.main.url(forResource: "AppIcon60x60@2x", withExtension: "png"), size: 56)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Solo \(info.to)").font(.headline)
                            Text("Mis à jour depuis la \(info.from)").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
                ForEach(info.notes) { note in
                    if !note.new.isEmpty {
                        Section(info.notes.count > 1 ? "Nouveautés \(note.version)" : "Nouveautés") {
                            ForEach(note.new, id: \.self) { Label($0, systemImage: "sparkles") }
                        }
                    }
                    if !note.fixes.isEmpty {
                        Section(info.notes.count > 1 ? "Corrections \(note.version)" : "Corrections") {
                            ForEach(note.fixes, id: \.self) { Label($0, systemImage: "wrench.and.screwdriver") }
                        }
                    }
                }
            }
            .navigationTitle("Mise à jour installée")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Continuer") { dismiss() }.fontWeight(.semibold) }
        }
        .presentationDetents([.medium, .large])
    }
}
