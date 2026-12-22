import SwiftUI

/// État de l'iPhone, mis à jour toutes les 3 secondes.
struct DeviceView: View {
    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 3)) { _ in DeviceDetails(state: .read()) }
                .navigationTitle("iPhone")
                .homeButton()
        }
        .onAppear { UIDevice.current.isBatteryMonitoringEnabled = true }
        .onDisappear { UIDevice.current.isBatteryMonitoringEnabled = false }
    }
}

private struct DeviceState {
    var battery: Float
    var charging: UIDevice.BatteryState
    var free: Int64
    var total: Int64
    var heat: ProcessInfo.ThermalState
    var lowPower: Bool
    /// Temps depuis le démarrage, veille comprise.
    var uptime: TimeInterval

    @MainActor
    static func read() -> DeviceState {
        let device = UIDevice.current, process = ProcessInfo.processInfo
        let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        return DeviceState(battery: device.batteryLevel, charging: device.batteryState,
                           free: values?.volumeAvailableCapacityForImportantUsage ?? 0, total: Int64(values?.volumeTotalCapacity ?? 0),
                           heat: process.thermalState, lowPower: process.isLowPowerModeEnabled, uptime: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9)
    }

    /// « iPhone17,1 » : le modèle exact, tel qu'Apple le nomme.
    static let model: String = {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }()
}

private struct DeviceDetails: View {
    let state: DeviceState

    var body: some View {
        List {
            Section("Batterie") {
                if state.battery >= 0 {
                    meter(Double(state.battery), title: Double(state.battery).formatted(.percent.precision(.fractionLength(0))),
                          detail: charging, tint: state.battery <= 0.2 ? .red : .green)
                } else {
                    Text("Niveau inconnu").foregroundStyle(.secondary)
                }
                LabeledContent("Économie d'énergie", value: state.lowPower ? String(localized: "Activée") : String(localized: "Désactivée"))
                LabeledContent("Température", value: heat)
            }
            if state.total > 0 {
                Section("Stockage") {
                    meter(Double(state.total - state.free) / Double(state.total), title: String(localized: "\(size(state.free)) libres"),
                          detail: String(localized: "sur \(size(state.total))"), tint: state.free < state.total / 10 ? .orange : .accentColor)
                }
            }
            Section("Appareil") {
                LabeledContent("Modèle", value: DeviceState.model)
                LabeledContent("Version", value: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
                LabeledContent("Mémoire", value: ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory))
                LabeledContent("Cœurs du processeur", value: "\(ProcessInfo.processInfo.processorCount)")
                LabeledContent("Allumé depuis", value: Duration.seconds(state.uptime).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2)))
            }
            .textSelection(.enabled)
        }
    }

    private func meter(_ value: Double, title: String, detail: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.title2.weight(.semibold).monospacedDigit())
                Spacer()
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            ProgressView(value: min(1, max(0, value))).tint(tint)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private var charging: String {
        switch state.charging {
        case .charging: return String(localized: "En charge")
        case .full: return String(localized: "Chargée")
        default: return String(localized: "Sur batterie")
        }
    }

    private var heat: String {
        switch state.heat {
        case .nominal: return String(localized: "Normale")
        case .fair: return String(localized: "Tiède")
        case .serious: return String(localized: "Chaude")
        case .critical: return String(localized: "Trop chaude")
        @unknown default: return String(localized: "Inconnue")
        }
    }
}
