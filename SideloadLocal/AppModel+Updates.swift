import Foundation
import UIKit

/// Mises à jour des apps : sources GitHub / AltStore, vérifications, retour en arrière.
extension AppModel {

    // MARK: - Version de référence

    /// Version installée, dans la façon de numéroter de la source. Si l'app n'a jamais
    /// été installée depuis la source, on cherche la version de la source qui contient
    /// celle de l'IPA (« 9.2.2 » dans « 7.5.1-9.2.2 »).
    func baseline(for app: SideloadedApp, in versions: [AvailableVersion]) -> String? {
        if let v = app.sourceVersion, !v.isEmpty { return v }
        guard let ipa = app.version, !ipa.isEmpty else { return nil }
        let ipaGroups = VersionCompare.groups(ipa)
        if let match = versions.first(where: { $0.version == ipa })
            ?? versions.first(where: { ipaGroups.count == 1 && VersionCompare.groups($0.version).contains(ipaGroups[0]) }) {
            return match.version
        }
        return ipa
    }

    /// La version la plus récente qui est sûrement plus récente que celle installée
    /// (et que la version ignorée). Jamais une version plus ancienne ou incomparable.
    func newestUpdate(for app: SideloadedApp, in versions: [AvailableVersion]) -> AvailableVersion? {
        guard let base = baseline(for: app, in: versions) else { return nil }
        var best: AvailableVersion?
        for v in versions where !v.prerelease && VersionCompare.compare(v.version, to: base) == .newer {
            if let ignored = app.ignoredVersion, VersionCompare.compare(v.version, to: ignored) != .newer { continue }
            if let b = best, VersionCompare.compare(v.version, to: b.version) != .newer { continue }
            best = v
        }
        return best
    }

    /// Classement d'une version par rapport à celle installée (pour l'écran des versions).
    func order(of version: AvailableVersion, for app: SideloadedApp, in versions: [AvailableVersion]) -> VersionOrder {
        guard let base = baseline(for: app, in: versions) else { return .unknown }
        return VersionCompare.compare(version.version, to: base)
    }

    var appsWithUpdates: [SideloadedApp] { apps.filter { $0.available != nil } }

    // MARK: - Recherche des mises à jour

    /// Regarde la source de chaque app. `manual` : bouton ; sinon au plus toutes les 6 h.
    func checkAppUpdates(manual: Bool) async {
        guard !checkingAppUpdates else { return }
        if !manual, let last = lastAppUpdateCheck, Date().timeIntervalSince(last) < 6 * 3600 { return }
        lastAppUpdateCheck = Date()
        checkingAppUpdates = true
        defer { checkingAppUpdates = false }
        var found = 0, failed = 0
        for app in apps where app.source != nil {
            guard let source = app.source else { continue }
            do {
                let result = try await SourceClient.versions(bundleID: app.sourceBundleID ?? Self.baseBundleID(app.bundleID ?? ""),
                                                             appName: app.name, source: source)
                let update = newestUpdate(for: app, in: result.versions)
                guard let i = apps.firstIndex(where: { $0.id == app.id }) else { continue }
                if apps[i].available != update {
                    apps[i].available = update
                    if let update { append("Nouvelle version de « \(app.name) » : \(app.displayVersion ?? "?") → \(update.version) (\(source.label))") }
                }
                if update != nil { found += 1 }
            } catch {
                failed += 1
                if manual { append("Mises à jour de « \(app.name) » : \(error.localizedDescription)") }
            }
        }
        LibraryStore.save(apps)
        appUpdatesSummary = found == 0 ? "Tes apps sont à jour." : "\(found) mise(s) à jour disponible(s)."
        if failed > 0 { appUpdatesSummary += " \(failed) source(s) injoignable(s)." }
        if !manual, found > 0, UIApplication.shared.applicationState != .active {
            Self.notify("Nouvelles versions", appsWithUpdates.map(\.name).joined(separator: ", "))
        }
        if manual || shouldDiscover { await discoverSources() }
    }

    /// Toutes les versions de la source d'une app (écran « Versions »).
    func versions(for app: SideloadedApp) async throws -> SourceVersions {
        guard let source = app.source else { throw EngineError(message: "Pas de source pour cette app.") }
        return try await SourceClient.versions(bundleID: app.sourceBundleID ?? Self.baseBundleID(app.bundleID ?? ""),
                                               appName: app.name, source: source)
    }

    func setSource(_ source: UpdateSource?, for app: SideloadedApp) {
        guard let i = apps.firstIndex(where: { $0.id == app.id }) else { return }
        apps[i].source = source
        apps[i].suggestedSource = nil
        apps[i].available = nil
        LibraryStore.save(apps)
        append(source.map { "Source de « \(app.name) » : \($0.label)" } ?? "« \(app.name) » n'a plus de source de mises à jour.")
        if source != nil { Task { await self.checkAppUpdates(manual: true) } }
    }

    /// Ne plus proposer cette version (ni les plus anciennes).
    func ignore(_ version: AvailableVersion, for app: SideloadedApp) {
        guard let i = apps.firstIndex(where: { $0.id == app.id }) else { return }
        apps[i].ignoredVersion = version.version
        apps[i].available = nil
        LibraryStore.save(apps)
        append("Version \(version.version) de « \(app.name) » ignorée.")
    }

    // MARK: - Installation d'une version

    /// Télécharge `url` dans un fichier temporaire, avec la barre d'avancée.
    func download(_ url: URL, for id: UUID) async throws -> URL {
        let delegate = DownloadProgress { [weak self] fraction in
            Task { @MainActor in
                guard let self, self.busyApp == id else { return }
                self.progress = fraction
            }
        }
        let (temp, response) = try await URLSession.shared.download(from: url, delegate: delegate)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        guard status == 200 else { throw EngineError(message: "\(url.host ?? "serveur") a répondu \(status)") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("telechargement-\(UUID().uuidString).ipa")
        try FileManager.default.moveItem(at: temp, to: file)
        return file
    }

    /// Installe une version de la source. `explicit` : choisie à la main dans la liste
    /// des versions (une version plus ancienne est alors permise, après confirmation).
    @discardableResult
    func installVersion(_ version: AvailableVersion, for app: SideloadedApp, explicit: Bool) async -> Bool {
        guard !isBusy else { append("Une autre opération est en cours : réessaie quand elle est finie."); return false }
        busyApp = app.id
        progress = 0
        step = "Téléchargement de \(version.version)…"
        append("Téléchargement de « \(app.name) » \(version.version) (\(version.sourceName))…")
        var file: URL?
        defer { if let file { try? FileManager.default.removeItem(at: file) } }
        do {
            let downloaded = try await download(version.url, for: app.id)
            file = downloaded
            guard let details = readIPADetails(downloaded, iconURL: nil) else { throw EngineError(message: "le fichier téléchargé n'est pas une IPA lisible") }
            // 1. Même app (même identifiant d'origine), sinon rien n'est installé.
            let expected = app.sourceBundleID ?? Self.baseBundleID(app.bundleID ?? "")
            guard details.bundleID == expected else {
                throw EngineError(message: "ce n'est pas la même app (\(details.bundleID) au lieu de \(expected)) : rien n'est installé")
            }
            if !explicit {
                // 2. Jamais de retour en arrière tout seul : la version lue dans l'IPA compte.
                if let current = app.version, VersionCompare.compare(details.version, to: current) == .older {
                    throw EngineError(message: "l'IPA téléchargée est plus ancienne (\(details.version) < \(current)) : refusée")
                }
                // 3. Même mod : les mêmes fichiers de tweak que l'IPA installée.
                if let mine = app.fingerprint, !mine.isEmpty, Set(mine) != Set(details.fingerprint) {
                    throw EngineError(message: "ce n'est pas le même mod (fichiers \(details.fingerprint.joined(separator: ", ")) au lieu de \(mine.joined(separator: ", "))) : refusée. Choisis la version à la main si tu veux vraiment changer.")
                }
            }
            busyApp = nil
            guard let index = apps.firstIndex(where: { $0.id == app.id }) else { return false }
            // On garde l'IPA actuelle pour pouvoir revenir en arrière.
            var entry = apps[index]
            if let old = entry.previousURL { try? FileManager.default.removeItem(at: old) }
            if entry.hasIPA {
                entry.previousFileName = entry.fileName
                entry.previousVersion = entry.displayVersion
            }
            let adopted = try LibraryStore.adopt(downloaded, name: entry.name)
            file = nil
            entry.fileName = adopted.fileName
            if let icon = adopted.iconFile { entry.iconFile = icon }
            entry.version = adopted.version
            entry.buildVersion = adopted.buildVersion
            entry.fingerprint = adopted.fingerprint
            entry.sourceVersion = version.version
            entry.available = nil
            apps[index] = entry
            LibraryStore.save(apps)
            append("« \(entry.name) » \(version.version) vérifiée (même app\(explicit ? "" : ", pas plus ancienne, même mod")).")
            return await install(entry)
        } catch {
            busyApp = nil
            step = ""
            lastError = error.localizedDescription
            append("Mise à jour de « \(app.name) » impossible : \(error.localizedDescription)")
            return false
        }
    }

    /// Réinstalle l'IPA précédente (après une mise à jour qui ne convient pas).
    @discardableResult
    func rollback(_ app: SideloadedApp) async -> Bool {
        guard app.hasPrevious, let i = apps.firstIndex(where: { $0.id == app.id }), let previous = app.previousFileName else { return false }
        var entry = apps[i]
        let current = entry.fileName, currentVersion = entry.displayVersion
        entry.fileName = previous
        entry.previousFileName = current
        entry.sourceVersion = entry.previousVersion
        entry.previousVersion = currentVersion
        LibraryStore.readInfo(&entry)
        entry.available = nil
        // La version qu'on quitte ne sera pas reproposée.
        if let v = currentVersion { entry.ignoredVersion = v }
        apps[i] = entry
        LibraryStore.save(apps)
        append("Retour de « \(entry.name) » à la version \(entry.displayVersion ?? "précédente") (\(currentVersion ?? "?") ignorée).")
        return await install(entry)
    }

    // MARK: - Ajouter depuis un lien ou une source

    /// « Ajouter depuis un lien » : dépôt GitHub, lien direct vers une .ipa, ou source AltStore.
    func addFromLink(_ text: String) async {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: t), url.scheme?.hasPrefix("http") == true || UpdateSource.parse(t) != nil else {
            linkMessage = "Lien invalide. Colle un lien GitHub, un lien vers une .ipa ou une source AltStore."
            return
        }
        // Lien direct vers une IPA.
        if url.pathExtension.lowercased() == "ipa" {
            var source: UpdateSource?
            let parts = url.path.split(separator: "/").map(String.init)
            if url.host == "github.com", parts.count >= 4, parts[2] == "releases" { source = UpdateSource(kind: .github, location: "\(parts[0])/\(parts[1])") }
            let name = url.deletingPathExtension().lastPathComponent
            await addDownloaded(AvailableVersion(version: "", url: url, notes: "", size: 0, sourceName: url.host ?? "lien"), name: name, source: source)
            return
        }
        guard let source = UpdateSource.parse(t) else { linkMessage = "Lien non reconnu."; return }
        switch source.kind {
        case .altstore:
            do {
                let catalog = try await SourceClient.catalog(url)
                addUserSource(t)
                linkMessage = "Source « \(catalog.name) » ajoutée (\(catalog.apps.count) app(s)). Ouvre-la dans l'onglet Sources pour installer une app."
            } catch { linkMessage = "Source illisible : \(error.localizedDescription)" }
        case .github:
            do {
                let result = try await SourceClient.githubVersions(repo: source.location, appName: source.location.components(separatedBy: "/").last ?? "")
                guard let newest = result.versions.first(where: { !$0.prerelease }) ?? result.versions.first else {
                    linkMessage = result.note ?? "Aucune IPA dans ce dépôt."
                    return
                }
                await addDownloaded(newest, name: source.location.components(separatedBy: "/").last ?? "App", source: source)
            } catch { linkMessage = "GitHub : \(error.localizedDescription)" }
        }
    }

    /// Installe une app d'une source AltStore (onglet Sources).
    func installFromCatalog(_ catalogApp: SourceClient.CatalogApp, sourceURL: String, version: AvailableVersion? = nil) async {
        guard let v = version ?? catalogApp.versions.first else { linkMessage = "Aucune version téléchargeable."; return }
        let source = UpdateSource(kind: .altstore, location: sourceURL)
        // Déjà dans « Mes apps » : c'est une mise à jour (avec ses vérifications).
        if let existing = apps.first(where: { $0.sourceBundleID == catalogApp.bundleID && $0.hasIPA }) {
            if existing.source != source { setSource(source, for: existing) }
            await installVersion(v, for: existing, explicit: version != nil)
            return
        }
        await addDownloaded(v, name: catalogApp.name, source: source)
    }

    /// Télécharge une IPA, l'ajoute à « Mes apps » avec sa source, puis l'installe.
    private func addDownloaded(_ version: AvailableVersion, name: String, source: UpdateSource?) async {
        guard !isBusy else { linkMessage = "Une autre opération est en cours."; return }
        let id = UUID()
        busyApp = id
        progress = 0
        step = "Téléchargement de \(name)…"
        append("Téléchargement de « \(name) » depuis \(version.url.host ?? "le lien")…")
        do {
            let file = try await download(version.url, for: id)
            busyApp = nil
            step = ""
            var app = try LibraryStore.adopt(file, name: name)
            app.source = source
            app.sourceVersion = version.version.isEmpty ? nil : version.version
            if isSelf(app) {
                append("C'est Sideload Local : mise à jour sur place.")
                await updateSelf(from: app)
                return
            }
            if let i = apps.firstIndex(where: { !$0.hasIPA && $0.sourceBundleID == app.sourceBundleID }) {
                // App trouvée sur l'iPhone sans IPA : on la complète.
                apps[i].fileName = app.fileName
                apps[i].source = source
                apps[i].sourceVersion = app.sourceVersion
                apps[i].version = app.version
                apps[i].fingerprint = app.fingerprint
                if apps[i].iconFile == nil { apps[i].iconFile = app.iconFile }
                app = apps[i]
            } else {
                apps.insert(app, at: 0)
            }
            LibraryStore.save(apps)
            linkMessage = "« \(app.name) » \(app.displayVersion ?? "") ajoutée\(source.map { ", mises à jour depuis \($0.label)" } ?? "")."
            await install(app)
        } catch {
            busyApp = nil
            step = ""
            linkMessage = "Téléchargement impossible : \(error.localizedDescription)"
            append(linkMessage ?? "")
        }
    }

    func addUserSource(_ url: String) {
        var list = SourceStore.userSources
        if !list.contains(url) { list.append(url) }
        SourceStore.userSources = list
        objectWillChange.send()
    }

    func removeUserSource(_ url: String) {
        SourceStore.userSources = SourceStore.userSources.filter { $0 != url }
        objectWillChange.send()
    }

    // MARK: - Recherche automatique de sources

    private var shouldDiscover: Bool {
        let last = UserDefaults.standard.object(forKey: "lastDiscovery") as? Date ?? .distantPast
        return Date().timeIntervalSince(last) > 24 * 3600
    }

    private func ignoredSuggestionKey(_ app: SideloadedApp, _ source: UpdateSource) -> String {
        "\(app.sourceBundleID ?? "")|\(source.location)"
    }

    /// Pour les apps sans source : cherche dans les sources AltStore (les tiennes et la
    /// liste connue) une app de même identifiant, puis sur GitHub par nom. Ce n'est
    /// qu'une proposition : rien n'est adopté ni installé sans toi.
    func discoverSources() async {
        UserDefaults.standard.set(Date(), forKey: "lastDiscovery")
        let ignored = Set(UserDefaults.standard.stringArray(forKey: "ignoredSuggestions") ?? [])
        let candidates = apps.filter { $0.source == nil && $0.suggestedSource == nil && ($0.sourceBundleID ?? "").isEmpty == false && !isSelf($0) }
        guard !candidates.isEmpty else { return }
        let known = await SourceStore.knownSources()
        var catalogs: [(String, SourceClient.Catalog)] = []
        for link in Array(Set(SourceStore.userSources + known)).sorted() {
            guard let url = URL(string: link), let catalog = try? await SourceClient.catalog(url) else { continue }
            catalogs.append((link, catalog))
        }
        var suggested = 0
        for app in candidates {
            let bundleID = app.sourceBundleID ?? ""
            var proposal: UpdateSource?
            for (link, catalog) in catalogs where catalog.apps.contains(where: { $0.bundleID == bundleID && !$0.versions.isEmpty }) {
                let source = UpdateSource(kind: .altstore, location: link)
                if !ignored.contains(ignoredSuggestionKey(app, source)) { proposal = source; break }
            }
            if proposal == nil {
                // GitHub : seulement les dépôts dont le nom contient celui de l'app, et qui publient des .ipa.
                let token = app.name.lowercased().filter { $0.isLetter || $0.isNumber }
                for repo in await SourceClient.searchGitHub(appName: app.name).prefix(3) {
                    let repoName = repo.location.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "/" }
                    guard !token.isEmpty, repoName.contains(token), !ignored.contains(ignoredSuggestionKey(app, repo)),
                          let result = try? await SourceClient.githubVersions(repo: repo.location, appName: app.name),
                          !result.versions.isEmpty else { continue }
                    proposal = repo
                    break
                }
            }
            if let proposal, let i = apps.firstIndex(where: { $0.id == app.id }) {
                apps[i].suggestedSource = proposal
                suggested += 1
                append("Source possible pour « \(app.name) » : \(proposal.label) (à confirmer dans l'onglet Sources).")
            }
        }
        if suggested > 0 { LibraryStore.save(apps) }
    }

    func acceptSuggestion(for app: SideloadedApp) {
        guard let source = app.suggestedSource else { return }
        setSource(source, for: app)
    }

    func rejectSuggestion(for app: SideloadedApp) {
        guard let source = app.suggestedSource, let i = apps.firstIndex(where: { $0.id == app.id }) else { return }
        var ignored = UserDefaults.standard.stringArray(forKey: "ignoredSuggestions") ?? []
        ignored.append(ignoredSuggestionKey(app, source))
        UserDefaults.standard.set(ignored, forKey: "ignoredSuggestions")
        apps[i].suggestedSource = nil
        LibraryStore.save(apps)
    }
}
