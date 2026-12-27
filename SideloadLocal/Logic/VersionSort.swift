import Foundation

/// Regroupe les versions d'une même app, que beaucoup de sources publient comme des apps séparées.
enum VersionSort {
    /// « Halide 3.5.2 », « Halide v3.5.2 » et « halide » donnent « halide ».
    static func groupName(_ name: String, version: String) -> String {
        var text = name.lowercased()
        if version.contains(where: \.isNumber) {
            for part in ["(v\(version))", "(\(version))", "v\(version)", version] { text = text.replacingOccurrences(of: part.lowercased(), with: "") }
        }
        let clean = text.trimmingCharacters(in: CharacterSet(charactersIn: " -_·|()[]"))
        return clean.isEmpty ? name.lowercased() : clean
    }

    /// « 7.5.1-9.2.2 » : d'abord [7, 5, 1], puis [9, 2, 2].
    private static func numbers(_ version: String) -> (main: [Int], rest: [Int]) {
        let parts = version.split(whereSeparator: { "-_ +(".contains($0) }).map { $0.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) } }
            .filter { !$0.isEmpty }
        return (parts.first ?? [], Array(parts.dropFirst().joined()))
    }

    private static func compare(_ a: [Int], _ b: [Int]) -> Int {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    /// Numéro principal, puis date, puis le reste du numéro (« 3.0-beta2 » avant « 3.0-beta1 »).
    static func isNewer(_ a: (version: String, date: Date?), than b: (version: String, date: Date?)) -> Bool {
        let x = numbers(a.version), y = numbers(b.version)
        let main = compare(x.main, y.main)
        if main != 0 { return main > 0 }
        if let first = a.date, let second = b.date, first != second { return first > second }
        return compare(x.rest, y.rest) > 0
    }
}
