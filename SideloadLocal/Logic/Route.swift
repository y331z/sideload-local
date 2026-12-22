import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Point sur la Terre, avec les calculs utiles aux trajets.
struct GeoPoint: Codable, Hashable {
    var latitude: Double
    var longitude: Double

    private static let radius = 6_371_000.0

    var isValid: Bool { latitude.isFinite && longitude.isFinite && abs(latitude) <= 90 && abs(longitude) <= 180 }

    /// Distance en mètres (formule de haversine).
    func distance(to other: GeoPoint) -> Double {
        let a = latitude * .pi / 180, b = other.latitude * .pi / 180
        let dLat = b - a, dLon = (other.longitude - longitude) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(a) * cos(b) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * Self.radius * asin(min(1, sqrt(h)))
    }

    /// Cap vers un autre point, en degrés (0 = nord, 90 = est).
    func bearing(to other: GeoPoint) -> Double {
        let a = latitude * .pi / 180, b = other.latitude * .pi / 180
        let d = (other.longitude - longitude) * .pi / 180
        let angle = atan2(sin(d) * cos(b), cos(a) * sin(b) - sin(a) * cos(b) * cos(d)) * 180 / .pi
        return angle < 0 ? angle + 360 : angle
    }

    /// Point situé à `meters` dans la direction `bearing`.
    func moved(bearing: Double, meters: Double) -> GeoPoint {
        let d = meters / Self.radius, t = bearing * .pi / 180
        let a = latitude * .pi / 180, o = longitude * .pi / 180
        let lat = asin(max(-1, min(1, sin(a) * cos(d) + cos(a) * sin(d) * cos(t))))
        let lon = o + atan2(sin(t) * sin(d) * cos(a), cos(d) - sin(a) * sin(lat))
        var degrees = lon * 180 / .pi
        if degrees > 180 { degrees -= 360 } else if degrees < -180 { degrees += 360 }
        return GeoPoint(latitude: lat * 180 / .pi, longitude: degrees)
    }
}

/// Suite de points parcourue à une distance donnée du départ.
struct RoutePath: Equatable {
    let points: [GeoPoint]
    /// Distance depuis le départ, pour chaque point.
    private let marks: [Double]
    var length: Double { marks.last ?? 0 }

    /// `closed` : ajoute le retour au départ (parcours en boucle).
    init?(_ raw: [GeoPoint], closed: Bool = false) {
        var list: [GeoPoint] = []
        for p in raw where p.isValid && p != list.last { list.append(p) }
        if closed, let first = list.first, let last = list.last, first.distance(to: last) > 1 { list.append(first) }
        guard list.count >= 2 else { return nil }
        var total = 0.0
        var marks = [0.0]
        for i in 1..<list.count {
            total += list[i - 1].distance(to: list[i])
            marks.append(total)
        }
        guard total > 1 else { return nil }
        points = list
        self.marks = marks
    }

    /// Numéro du segment qui contient la distance `d` (recherche par moitiés).
    private func segment(at d: Double) -> Int {
        var low = 0, high = marks.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if marks[middle] <= d { low = middle } else { high = middle }
        }
        return low
    }

    func point(at distance: Double) -> GeoPoint {
        let d = min(max(0, distance), length)
        let i = segment(at: d)
        let step = marks[i + 1] - marks[i]
        guard step > 0 else { return points[i] }
        return points[i].moved(bearing: points[i].bearing(to: points[i + 1]), meters: d - marks[i])
    }

    /// Virage dans les `ahead` prochains mètres, en degrés (0 = tout droit).
    func turn(at distance: Double, ahead: Double) -> Double {
        let here = point(at: distance), middle = point(at: distance + ahead / 2), end = point(at: distance + ahead)
        guard here.distance(to: middle) > 0.5, middle.distance(to: end) > 0.5 else { return 0 }
        let delta = abs(here.bearing(to: middle) - middle.bearing(to: end))
        return min(delta, 360 - delta)
    }
}

enum LoopMode: String, Codable, CaseIterable, Identifiable {
    case once, loop, backAndForth
    var id: String { rawValue }
}

/// Avance le long d'un parcours, une étape de temps à la fois.
struct RouteRunner {
    let path: RoutePath
    var mode: LoopMode
    private(set) var distance = 0.0
    private(set) var backwards = false
    private(set) var finished = false

    init(path: RoutePath, mode: LoopMode) {
        self.path = path
        self.mode = mode
    }

    var position: GeoPoint { path.point(at: distance) }
    var remaining: Double { max(0, backwards ? distance : path.length - distance) }
    var fraction: Double { path.length > 0 ? (backwards ? 1 - distance / path.length : distance / path.length) : 0 }
    /// Virage à venir dans le sens de la marche.
    func turn(ahead: Double) -> Double { path.turn(at: backwards ? max(0, distance - ahead) : distance, ahead: ahead) }

    mutating func advance(_ meters: Double) {
        guard meters > 0, !finished else { return }
        var left = meters
        while left > 0 {
            let room = backwards ? distance : path.length - distance
            if left < room { distance += backwards ? -left : left; return }
            left -= room
            switch mode {
            case .once:
                distance = backwards ? 0 : path.length
                finished = true
                return
            case .loop:
                distance = 0
                backwards = false
            case .backAndForth:
                distance = backwards ? 0 : path.length
                backwards.toggle()
            }
        }
    }
}

/// Vitesse qui varie un peu et position GPS qui tremble, comme en vrai.
struct RealisticMotion {
    private var factor = 1.0
    private var speed = 0.0
    private var east = 0.0
    private var north = 0.0

    /// Vitesse réelle (m/s) pour la vitesse voulue `target`. Démarrage et arrêt progressifs,
    /// ralentissement dans les virages, petites variations.
    mutating func speed(target: Double, turn: Double, remaining: Double, dt: Double, random: () -> Double = { Double.random(in: -1...1) }) -> Double {
        factor = min(1.12, max(0.85, factor + (1 - factor) * 0.1 * dt + random() * 0.04 * dt.squareRoot()))
        var wanted = target * factor
        // À pied, un virage ne change rien ; en voiture, on freine.
        if target > 3 { wanted = min(wanted, max(3, target * (1 - min(turn, 120) / 150))) }
        // Freinage régulier avant l'arrivée : v² = 2·a·d.
        let braking = target > 3 ? 2.0 : 1.0
        wanted = min(wanted, max(0.6, (2 * braking * max(0, remaining)).squareRoot()))
        let change = (wanted > speed ? (target > 3 ? 2.5 : 1.0) : 4.0) * dt
        speed += max(-change, min(change, wanted - speed))
        return max(0, speed)
    }

    /// Oublie l'élan (pause, arrêt).
    mutating func halt() { speed = 0 }

    /// Décalage de quelques mètres qui glisse lentement (jamais plus de 6 m).
    mutating func jitter(_ p: GeoPoint, random: () -> Double = { Double.random(in: -1...1) }) -> GeoPoint {
        east = max(-4, min(4, east * 0.92 + random() * 0.8))
        north = max(-4, min(4, north * 0.92 + random() * 0.8))
        let meters = (east * east + north * north).squareRoot()
        guard meters > 0.01 else { return p }
        return p.moved(bearing: atan2(east, north) * 180 / .pi, meters: meters)
    }
}

// MARK: - GPX

/// Lit et écrit les fichiers GPX (Strava, Komoot, montres…).
enum GPX {
    struct Track: Equatable { var name: String; var points: [GeoPoint] }

    /// Trace si le fichier en a une, sinon itinéraire, sinon points isolés.
    static func parse(_ data: Data) -> Track? {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else { return nil }
        guard let points = [reader.track, reader.route, reader.waypoints].first(where: { $0.count >= 2 }) else { return nil }
        return Track(name: reader.name.trimmingCharacters(in: .whitespacesAndNewlines), points: points)
    }

    static func write(name: String, points: [GeoPoint]) -> String {
        let safe = name.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        let posix = Locale(identifier: "en_US_POSIX")
        let lines = points.map { String(format: "      <trkpt lat=\"%.7f\" lon=\"%.7f\"/>", locale: posix, $0.latitude, $0.longitude) }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Solo" xmlns="http://www.topografix.com/GPX/1/1">
          <trk>
            <name>\(safe)</name>
            <trkseg>
        \(lines.joined(separator: "\n"))
            </trkseg>
          </trk>
        </gpx>

        """
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var track: [GeoPoint] = [], route: [GeoPoint] = [], waypoints: [GeoPoint] = []
        var name = ""
        private var path: [String] = []

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            // « gpx:trkpt » et « trkpt » sont la même balise.
            let tag = element.split(separator: ":").last.map(String.init) ?? element
            path.append(tag)
            guard ["trkpt", "rtept", "wpt"].contains(tag), let lat = attributes["lat"].flatMap(Double.init), let lon = attributes["lon"].flatMap(Double.init) else { return }
            let point = GeoPoint(latitude: lat, longitude: lon)
            guard point.isValid else { return }
            switch tag {
            case "trkpt": track.append(point)
            case "rtept": route.append(point)
            default: waypoints.append(point)
            }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) { path.removeLast() }

        func parser(_ parser: XMLParser, foundCharacters text: String) {
            // Nom de la trace ou du fichier, pas celui de chaque point.
            if path.last == "name", ["trk", "rte", "metadata"].contains(path.dropLast().last ?? "") { name += text }
        }
    }
}
