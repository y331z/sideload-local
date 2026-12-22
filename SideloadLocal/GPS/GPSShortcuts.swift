import AppIntents
import CoreLocation

/// Favori proposé dans Raccourcis et à Siri.
struct PlaceEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Lieu favori"
    static var defaultQuery = PlaceQuery()

    let id: UUID
    let name: String
    let latitude: Double
    let longitude: Double

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    init(_ place: Place) {
        id = place.id
        name = place.name
        latitude = place.latitude
        longitude = place.longitude
    }
}

struct PlaceQuery: EntityStringQuery {
    private var all: [PlaceEntity] { PlaceStore.load("favorites").map(PlaceEntity.init) }

    func entities(for identifiers: [UUID]) async throws -> [PlaceEntity] { all.filter { identifiers.contains($0.id) } }
    func entities(matching string: String) async throws -> [PlaceEntity] { all.filter { $0.name.localizedStandardContains(string) } }
    func suggestedEntities() async throws -> [PlaceEntity] { all }
}

struct GoToPlaceIntent: AppIntent {
    static var title: LocalizedStringResource = "Aller à un favori"
    static var description = IntentDescription("Met la position simulée sur un de tes lieux favoris.")
    /// iOS n'autorise le maintien en arrière-plan que si l'app a été ouverte.
    static var openAppWhenRun = true

    @Parameter(title: "Lieu") var place: PlaceEntity

    static var parameterSummary: some ParameterSummary { Summary("Aller à \(\.$place)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = GPSModel.shared
        await model.waitUntilFree()
        await model.moveTo(CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude))
        if let error = model.errorMessage { return .result(dialog: "\(error)") }
        return .result(dialog: "Position simulée : \(place.name).")
    }
}

struct StopSimulationIntent: AppIntent {
    static var title: LocalizedStringResource = "Arrêter la simulation"
    static var description = IntentDescription("Rend sa vraie position à l'iPhone.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = GPSModel.shared
        await model.waitUntilFree()
        guard model.isActive else { return .result(dialog: "Aucune simulation en cours.") }
        await model.stop()
        return .result(dialog: "Simulation arrêtée.")
    }
}

