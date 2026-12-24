import SwiftUI

/// Grand titre et boutons ronds en haut de la bibliothèque.
struct LibraryHeader<Actions: View>: View {
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 10) {
            Text("Bibliothèque").font(.largeTitle.bold()).lineLimit(1).minimumScaleFactor(0.6).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            RoundButton(systemImage: "gearshape", label: "Réglages") { SoloModel.shared.open(.settings) }
            Menu { actions } label: {
                Image(systemName: "plus").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .glass(Circle())
            .accessibilityLabel("Ajouter")
        }
    }
}

/// Avec quoi les apps sont signées, et quand elles seront re-signées, façon carte bancaire.
struct SigningCard: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title2.bold()).lineLimit(1)
            Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 24)
            HStack(alignment: .bottom) {
                Label(renewal, systemImage: model.autoRefresh ? "arrow.triangle.2.circlepath" : "pause.circle")
                    .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 12)
                Button(isEmpty ? "Se connecter" : "Gérer") { model.sidePanel = .account }
                    .buttonStyle(.accent).buttonBorderShape(.capsule).fontWeight(.semibold)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, minHeight: 176, alignment: .leading)
        .background {
            shape.fill(Color(.secondarySystemGroupedBackground))
                .overlay { Guilloche().stroke(Color.primary.opacity(0.08), lineWidth: 0.7).clipShape(shape) }
                .overlay { shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5) }
        }
    }

    private var isEmpty: Bool { model.defaultCertificate == nil && model.appleID == nil }

    private var title: String {
        if let cert = model.defaultCertificate { return cert.title }
        return model.appleID == nil ? String(localized: "Aucun compte ni certificat") : String(localized: "Compte Apple gratuit")
    }

    private var detail: String {
        if let cert = model.defaultCertificate {
            guard let date = cert.expires else { return cert.name }
            let day = date.formatted(date: .long, time: .omitted)
            return cert.isExpired ? String(localized: "Expiré le \(day)") : String(localized: "Valable jusqu'au \(day)")
        }
        guard model.appleID != nil else { return String(localized: "Ajoutes-en un pour signer des apps sur cet iPhone.") }
        return String(localized: "\(model.freeAppsInstalled)/3 apps, à re-signer tous les 7 jours")
    }

    private var renewal: String {
        guard model.autoRefresh else { return String(localized: "Re-signature automatique désactivée") }
        guard let next = model.nextAutoRefresh else { return String(localized: "Re-signature automatique") }
        return next <= Date() ? String(localized: "Re-signature dès que possible")
                              : String(localized: "Re-signature \(next.formatted(.relative(presentation: .named)))")
    }
}

/// Lignes ondulées qui se croisent, comme sur un billet.
struct Guilloche: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.maxX, y: rect.minY)
        let reach = Double(hypot(rect.width, rect.height))
        for ring in stride(from: reach * 0.32, to: reach, by: 26) {
            for phase in [0.0, Double.pi] {
                // Un quart de cercle autour du coin en haut à droite, dont le rayon ondule.
                for step in 0...90 {
                    let angle = Double.pi / 2 + Double(step) / 90 * Double.pi / 2
                    let radius = ring + 4 * sin(Double(step) / 90 * ring / 12 + phase)
                    let point = CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle))
                    if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
            }
        }
        return path
    }
}

/// « Sur cet iPhone » : le GPS et les outils de Solo, avec les apps installées.
struct OnThisPhone: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sur cet iPhone").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    tool(.gps)
                    ForEach(model.apps.filter(\.isInstalled)) { app in
                        tile(app.name) { AppIconView(url: app.iconURL, size: 64) } detail: {
                            RemainingTime(expires: app.expiresAt, installed: true).font(.caption)
                        } action: {
                            // Sa fiche est dans la bibliothèque : re-signer, versions, données…
                            model.openedApp = app.id
                            model.tab = 0
                        }
                    }
                    ForEach(SoloTool.builtIn.filter { $0 != .gps }) { tool($0) }
                }
                .padding(.horizontal, 16)
            }
            .padding(.horizontal, -16)
        }
    }

    private func tool(_ tool: SoloTool) -> some View {
        tile(tool.title) { ToolIcon(tool: tool, size: 64) } detail: {
            Text("Ouvrir").font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 4)
                .background(Color.primary.opacity(0.12), in: Capsule())
        } action: { SoloModel.shared.open(.tool(tool)) }
    }

    private func tile<Icon: View, Detail: View>(_ name: String, @ViewBuilder icon: () -> Icon, @ViewBuilder detail: () -> Detail,
                                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                icon()
                Text(name).font(.caption.weight(.medium)).lineLimit(1)
                detail()
            }
            .frame(width: 78)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
    }
}

/// Dernières apps ajoutées à la bibliothèque, à installer ou déjà installées.
struct RecentlyAdded: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let recent = Array(model.apps.filter(\.hasIPA).prefix(4))
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Text("Téléchargées récemment").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    ForEach(recent) { app in
                        HStack(spacing: 14) {
                            Button {
                                model.openedApp = app.id
                                model.tab = 0
                            } label: {
                                HStack(spacing: 14) {
                                    AppIconView(url: app.iconURL, size: 50)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(app.name).font(.body.weight(.medium)).lineLimit(1)
                                        Text(model.busyApp == app.id ? model.step : app.displayVersion ?? "").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if model.busyApp == app.id {
                                ProgressRing(value: model.progress).frame(width: 28, height: 28)
                            } else if app.isInstalled {
                                RemainingTime(expires: app.expiresAt, installed: true)
                            } else {
                                Button("Installer") { Task { await model.install(app) } }
                                    .buttonStyle(.bordered).buttonBorderShape(.capsule).tint(.primary).fontWeight(.semibold)
                                    .disabled(model.isBusy)
                            }
                        }
                        .padding(.vertical, 8)
                        if app.id != recent.last?.id { Divider().padding(.leading, 64) }
                    }
                }
                .modifier(StoreCard())
            }
        }
    }
}

struct ProgressRing: View {
    let value: Double

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.15), lineWidth: 4)
            Circle().trim(from: 0, to: min(1, max(0.02, value)))
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.2), value: value)
        }
        .padding(2)
        .accessibilityElement()
        .accessibilityLabel("Avancée")
        .accessibilityValue(Text(min(1, max(0, value)), format: .percent.precision(.fractionLength(0))))
    }
}

/// « Tu as copié un lien » : visible seulement si le presse-papiers contient une adresse.
/// iOS le dit sans donner le contenu ; rien n'est lu avant de toucher « Coller ».
struct CopiedLinkBanner: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("ignoredPasteboard") private var ignored = -1
    @State private var visible = false

    var body: some View {
        Group {
            if visible {
                HStack(spacing: 12) {
                    Image(systemName: "link").font(.title3).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Tu as copié un lien").font(.subheadline.weight(.medium))
                        Text("Ajoute ses apps au Store").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    PasteButton(payloadType: String.self) { texts in
                        Task { @MainActor in
                            hide()
                            if let text = texts.first { model.startLink(text) }
                        }
                    }
                    .buttonBorderShape(.capsule)
                    Button { hide() } label: { Image(systemName: "xmark").font(.footnote.bold()).foregroundStyle(.secondary).frame(width: 30, height: 44) }
                        .buttonStyle(.plain).accessibilityLabel("Fermer")
                }
                .modifier(StoreCard())
            }
        }
        .onAppear(perform: check)
        .onChange(of: scenePhase) { _, phase in if phase == .active { check() } }
    }

    private func hide() {
        ignored = UIPasteboard.general.changeCount
        visible = false
    }

    private func check() {
        let count = UIPasteboard.general.changeCount
        guard count != ignored else { visible = false; return }
        UIPasteboard.general.detectPatterns(for: [UIPasteboard.DetectionPattern.probableWebURL]) { result in
            let found = (try? result.get())?.isEmpty == false
            Task { @MainActor in visible = found }
        }
    }
}
