import Foundation

/// « Halide (Ombre 1.0.5 b5) » : le titre de l'app, le tweak ajouté et le numéro de ce tweak.
enum VariantName {
    private static let trimmed = CharacterSet(charactersIn: " -_–—·•|:+,&()[]{}")

    /// Nom sans parenthèses ni numéro de version : « Manic EMU v2.1.0 » donne « Manic EMU ».
    static func base(_ name: String) -> String {
        let plain = withoutBrackets(name)
        let words = plain.split(separator: " ").map(String.init)
        let end = words.indices.dropFirst().first { isVersion(words[$0]) } ?? words.count
        let result = words[..<end].joined(separator: " ").trimmingCharacters(in: trimmed)
        return result.isEmpty ? name : result
    }

    static func withoutBrackets(_ name: String) -> String {
        let cut = name.dropFirst().firstIndex { "([{|".contains($0) } ?? name.endIndex
        let result = name[..<cut].trimmingCharacters(in: trimmed)
        return result.isEmpty ? name : result
    }

    /// « 2.1.0 », « v2 » : oui. « 2 » seul : non, « Fruit Ninja 2 » n'est pas « Fruit Ninja ».
    private static func isVersion(_ word: String) -> Bool {
        let text = word.lowercased()
        if text.hasPrefix("v"), text.dropFirst().first?.isNumber == true { return true }
        return text.first?.isNumber == true && text.contains(".")
    }

    /// Titre commun à plusieurs noms : « NotesFaucon » et « NotesAigle » donnent « Notes ».
    static func title(_ names: [String]) -> String {
        guard let first = names.first else { return "" }
        let bases = names.prefix(80).map(base)
        let unique = Set(bases)
        if unique.count == 1 { return first == bases[0] ? first : bases[0] }
        var candidates = Set<String>()
        for text in unique {
            var previous: Character?
            // Débuts possibles : à chaque mot, et à chaque majuscule après une minuscule.
            for i in text.indices.dropFirst(3) {
                previous = text[text.index(before: i)]
                if text[i] == " " || (text[i].isUppercase && previous?.isLowercase == true) {
                    candidates.insert(text[..<i].trimmingCharacters(in: trimmed))
                }
            }
            candidates.insert(text)
        }
        let lower = names.prefix(80).map { $0.lowercased() }
        func score(_ text: String) -> Int { let t = text.lowercased(); return lower.filter { $0.contains(t) }.count }
        // Le plus partagé ; à égalité, le plus long, puis l'ordre alphabétique pour rester stable.
        return candidates.map { (text: $0, score: score($0)) }
            .max { a, b in (a.score, a.text.count, b.text) < (b.score, b.text.count, a.text) }?.text ?? bases[0]
    }

    /// Ce que le nom ajoute au titre. « Halide (Ombre 1.0.5 b5) » : tweak « Ombre », numéro « 1.0.5 b5 ».
    static func parse(_ name: String, title: String) -> (tweak: String, build: String) {
        var rest = name
        if let range = rest.range(of: title, options: .caseInsensitive) { rest.removeSubrange(range) }
        rest = rest.trimmingCharacters(in: trimmed)
        // « Ombre pour Halide ».
        for word in [" for", " pour"] where rest.lowercased().hasSuffix(word) { rest = String(rest.dropLast(word.count)).trimmingCharacters(in: trimmed) }
        guard !rest.isEmpty else { return ("", "") }
        guard let digit = rest.firstIndex(where: \.isNumber) else { return (rest, "") }
        var tweak = String(rest[..<digit])
        let build = String(rest[digit...])
        // « Ombre v1.0 » : le « v » va avec le numéro.
        for end in ["v", "b", "ver", "ver.", "version", "build"] where tweak.lowercased() == end || tweak.lowercased().hasSuffix(" " + end) || tweak.lowercased().hasSuffix("(" + end) {
            tweak.removeLast(end.count)
            break
        }
        return (tweak.trimmingCharacters(in: trimmed), build.trimmingCharacters(in: trimmed))
    }
}
