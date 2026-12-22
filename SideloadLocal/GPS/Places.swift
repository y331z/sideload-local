import Foundation
import CoreLocation
import SwiftUI

/// Un lieu gardé : favori nommé, ou position récente.
struct Place: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var latitude: Double
    var longitude: Double
    var date = Date()

    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
    var coordinatesText: String { String(format: "%.5f, %.5f", latitude, longitude) }

    /// Distance en mètres avec une autre position.
    func distance(to c: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: latitude, longitude: longitude).distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
    }
}

/// Favoris et récents, gardés dans les réglages de l'app.
enum PlaceStore {
    static func load(_ key: String) -> [Place] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([Place].self, from: data)) ?? []
    }

    static func save(_ places: [Place], _ key: String) {
        if let data = try? JSONEncoder().encode(places) { UserDefaults.standard.set(data, forKey: key) }
    }
}

/// Lit des coordonnées collées : « 48.8584, 2.2945 », « 48.8584 2.2945 », ou un lien
/// Google Maps (…/@48.85,2.29,…, ?q=48.85,2.29) ou Plans d'Apple (?ll=48.85,2.29).
enum CoordinateParser {
    static func parse(_ text: String) -> CLLocationCoordinate2D? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        // Liens : on cherche « @lat,lon » ou la valeur de ll / q / query / daddr / sll.
        if t.contains("://") || t.hasPrefix("maps.") {
            if let r = t.range(of: #"@(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)"#, options: .regularExpression) {
                return pair(String(t[r].dropFirst()))
            }
            if let components = URLComponents(string: t) {
                for item in components.queryItems ?? [] where ["ll", "q", "query", "daddr", "sll", "center", "coordinate"].contains(item.name) {
                    if let value = item.value, let c = pair(value) { return c }
                }
            }
            return nil
        }
        return pair(t)
    }

    /// Exactement deux nombres (séparés par une virgule, un point-virgule ou des espaces).
    private static func pair(_ text: String) -> CLLocationCoordinate2D? {
        let cleaned = text.replacingOccurrences(of: "°", with: " ")
        let numbers = cleaned
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " || $0 == "\t" || $0 == "\n" })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard numbers.count == 2, let lat = Double(numbers[0]), let lon = Double(numbers[1]) else { return nil }
        let c = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        guard CLLocationCoordinate2DIsValid(c), abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        return c
    }
}

/// Nom lisible d'une position (« Rue de Rivoli, Paris »), sinon ses coordonnées.
enum PlaceNamer {
    static func name(for c: CLLocationCoordinate2D) async -> String {
        let fallback = String(format: "%.5f, %.5f", c.latitude, c.longitude)
        guard let placemark = try? await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude)).first else {
            return fallback
        }
        let parts = [placemark.thoroughfare ?? placemark.name, placemark.locality ?? placemark.administrativeArea]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        let unique = parts.filter { seen.insert($0).inserted }
        return unique.isEmpty ? fallback : unique.joined(separator: ", ")
    }
}

// MARK: - Favoris et récents

struct PlacesSheet: View {
    @EnvironmentObject private var model: GPSModel
    @Environment(\.dismiss) private var dismiss
    /// Appelé quand on choisit un lieu (la carte s'y déplace).
    let go: (CLLocationCoordinate2D) -> Void
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        Task {
                            name = await PlaceNamer.name(for: model.coordinate)
                            naming = true
                        }
                    } label: {
                        Label("Ajouter la position du pin", systemImage: "star.fill")
                    }
                    .disabled(model.favorites.contains { $0.distance(to: model.coordinate) < 15 })
                } footer: {
                    Text(String(format: "Pin : %.5f, %.5f", model.latitude, model.longitude))
                }
                if !model.favorites.isEmpty {
                    Section("Favoris") {
                        ForEach(model.favorites) { place in
                            row(place, icon: "star.fill", tint: .yellow)
                        }
                        .onDelete { model.removeFavorites(at: $0) }
                        .onMove { model.moveFavorites(from: $0, to: $1) }
                    }
                }
                if !model.history.isEmpty {
                    Section {
                        ForEach(model.history) { place in
                            row(place, icon: "clock.arrow.circlepath", tint: .secondary)
                                .swipeActions(edge: .leading) {
                                    Button { model.addFavorite(name: place.name, at: place.coordinate) } label: { Label("Favori", systemImage: "star") }
                                        .tint(.yellow)
                                }
                        }
                    } header: {
                        HStack {
                            Text("Récents")
                            Spacer()
                            Button("Effacer") { model.clearHistory() }.font(.caption).textCase(nil)
                        }
                    }
                }
                if model.favorites.isEmpty && model.history.isEmpty {
                    Text("Aucun lieu pour l'instant. Les positions que tu utilises apparaîtront ici.")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Lieux")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { if !model.favorites.isEmpty { EditButton() } }
                ToolbarItem(placement: .topBarTrailing) { Button("Fermer") { dismiss() } }
            }
            .alert("Nouveau favori", isPresented: $naming) {
                TextField("Nom", text: $name)
                Button("Ajouter") { model.addFavorite(name: name, at: model.coordinate) }
                Button("Annuler", role: .cancel) {}
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ place: Place, icon: String, tint: Color) -> some View {
        Button {
            go(place.coordinate)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(tint).frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.name).foregroundStyle(.primary).lineLimit(1)
                    Text(place.coordinatesText).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                if place.distance(to: model.coordinate) < 15 {
                    Image(systemName: "mappin.circle.fill").foregroundStyle(model.isActive ? .green : .red)
                }
            }
        }
    }
}
