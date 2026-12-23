import WidgetKit
import SwiftUI
import ActivityKit

@main
struct SideloadLocalWidgets: WidgetBundle {
    var body: some Widget {
        ExpirationWidget()
        SigningLiveActivity()
    }
}

// MARK: - Jours restants

struct ExpirationEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
}

struct ExpirationProvider: TimelineProvider {
    private static let sample = WidgetSnapshot(items: [
        .init(id: "1", name: "Solo", expires: Date().addingTimeInterval(6.5 * 86_400)),
        .init(id: "2", name: "GPS Local", expires: Date().addingTimeInterval(3.5 * 86_400))
    ], updated: Date())

    func placeholder(in context: Context) -> ExpirationEntry { ExpirationEntry(date: Date(), snapshot: Self.sample) }

    func getSnapshot(in context: Context, completion: @escaping (ExpirationEntry) -> Void) {
        completion(ExpirationEntry(date: Date(), snapshot: context.isPreview ? Self.sample : WidgetSnapshot.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ExpirationEntry>) -> Void) {
        let snapshot = WidgetSnapshot.load()
        // Le nombre de jours change tout seul : une entrée toutes les 6 h pendant 2 jours.
        let entries = (0..<8).map { ExpirationEntry(date: Date().addingTimeInterval(Double($0) * 6 * 3600), snapshot: snapshot) }
        completion(Timeline(entries: entries, policy: .atEnd))
    }
}

struct ExpirationWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "expiration", provider: ExpirationProvider()) { entry in
            ExpirationView(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Jours restants")
        .description("Combien de temps il reste avant de devoir re-signer tes apps.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

struct ExpirationView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ExpirationEntry

    private var items: [WidgetSnapshot.Item] { (entry.snapshot?.items ?? []).sorted { $0.expires < $1.expires } }

    private func text(_ date: Date) -> String {
        if date <= entry.date { return String(localized: "Expirée") }
        let days = WidgetSnapshot.days(until: date, from: entry.date)
        return days == 0 ? "\(max(1, Int(date.timeIntervalSince(entry.date) / 3600))) h" : String(localized: "\(days) j")
    }

    private func color(_ date: Date) -> Color {
        let left = date.timeIntervalSince(entry.date)
        return left < 86_400 ? .red : left < 2 * 86_400 ? .orange : .green
    }

    var body: some View {
        if let first = items.first {
            switch family {
            case .accessoryInline:
                Text("\(first.name) : \(text(first.expires))")
            case .accessoryCircular:
                Gauge(value: min(7, max(0, first.expires.timeIntervalSince(entry.date) / 86_400)), in: 0...7) {
                    Image(systemName: "signature")
                } currentValueLabel: { Text(text(first.expires)) }
                .gaugeStyle(.accessoryCircular)
            case .accessoryRectangular:
                VStack(alignment: .leading) {
                    Text(first.name).font(.headline).lineLimit(1)
                    Text("Expire dans \(text(first.expires))").font(.caption)
                }
            case .systemMedium:
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(items.prefix(4)) { item in
                        HStack {
                            Text(item.name).font(.subheadline).lineLimit(1)
                            Spacer()
                            Text(text(item.expires)).font(.subheadline.bold().monospacedDigit()).foregroundStyle(color(item.expires))
                        }
                    }
                    Spacer(minLength: 0)
                }
            default:
                VStack(alignment: .leading, spacing: 4) {
                    Label("À re-signer", systemImage: "signature").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Text(text(first.expires)).font(.system(size: 38, weight: .bold, design: .rounded)).foregroundStyle(color(first.expires))
                        .minimumScaleFactor(0.5).lineLimit(1)
                    Text(first.name).font(.caption.bold()).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text(entry.snapshot == nil ? "Ouvre Solo" : "Aucune app installée").font(.caption).multilineTextAlignment(.center)
        }
    }
}

// MARK: - Dynamic Island

struct SigningLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SigningActivity.self) { context in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(context.state.appName, systemImage: symbol(context.state)).font(.headline).lineLimit(1)
                    Spacer()
                    Text(context.state.count).font(.caption).foregroundStyle(.secondary)
                }
                if let code = context.state.code {
                    PairingCode(code: code, step: context.state.step)
                } else {
                    ProgressView(value: context.state.progress) { Text(context.state.step).font(.caption) }
                }
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Image(systemName: symbol(context.state)).font(.title2) }
                DynamicIslandExpandedRegion(.trailing) {
                    if context.state.code == nil { Text(context.state.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit() }
                }
                DynamicIslandExpandedRegion(.center) { Text(context.state.appName).font(.headline).lineLimit(1) }
                DynamicIslandExpandedRegion(.bottom) {
                    if let code = context.state.code {
                        PairingCode(code: code, step: context.state.step)
                    } else {
                        ProgressView(value: context.state.progress) {
                            Text([context.state.count, context.state.step].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption)
                        }
                    }
                }
            } compactLeading: {
                Image(systemName: symbol(context.state))
            } compactTrailing: {
                if let code = context.state.code {
                    if code.isEmpty { Image(systemName: "ellipsis") } else { Text(code).font(.headline.monospacedDigit()) }
                } else {
                    Text(context.state.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                }
            } minimal: {
                if context.state.code == nil {
                    ProgressView(value: context.state.progress).progressViewStyle(.circular)
                } else {
                    Image(systemName: symbol(context.state))
                }
            }
        }
    }

    private func symbol(_ state: SigningActivity.ContentState) -> String {
        state.code == nil ? "arrow.down.app.fill" : "link"
    }
}

/// Jumelage : où aller dans Réglages, puis le code à taper.
struct PairingCode: View {
    let code: String
    let step: String

    var body: some View {
        VStack(spacing: 4) {
            if !code.isEmpty {
                Text(code).font(.system(size: 36, weight: .bold, design: .rounded)).monospacedDigit().tracking(6)
                    .accessibilityLabel(code.map { String($0) }.joined(separator: " "))
            }
            Text(step).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }
}
