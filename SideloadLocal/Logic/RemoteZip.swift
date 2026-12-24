import Foundation

/// Lit une IPA sur Internet sans la télécharger : seulement la table des fichiers (à la fin),
/// la fiche de l'app et son icône, soit quelques centaines de Ko.
enum RemoteZip {
    struct Entry: Equatable {
        let name: String
        let offset: Int
        let compressed: Int
        let size: Int
    }

    struct Piece {
        let offset: Int
        let data: Data
    }

    enum Problem: Error { case unreadable, tooBig }

    /// Taille de la fin de fichier demandée d'abord : contient la table de la plupart des IPA.
    static let tailSize = 262_144
    private static let tableLimit = 16_000_000
    private static let entryLimit = 4_000_000

    private static func number(_ data: Data, _ offset: Int, _ count: Int) -> Int {
        guard offset >= 0, offset + count <= data.count else { return 0 }
        var value: UInt64 = 0
        for i in (0..<count).reversed() { value = value << 8 | UInt64(data[data.startIndex + offset + i]) }
        return Int(clamping: value)
    }

    /// Place de la table des fichiers, lue dans la fin de l'archive.
    static func table(tail: Data, total: Int) -> Range<Int>? {
        let start = total - tail.count
        guard tail.count >= 22, start >= 0 else { return nil }
        var i = tail.count - 22
        while i >= 0, number(tail, i, 4) != 0x0605_4B50 { i -= 1 }
        guard i >= 0 else { return nil }
        var size = number(tail, i + 12, 4), offset = number(tail, i + 16, 4)
        // Zip64 : les vraies valeurs sont dans un autre bloc, juste avant.
        if size == 0xFFFF_FFFF || offset == 0xFFFF_FFFF || number(tail, i + 10, 2) == 0xFFFF {
            if i >= 20, number(tail, i - 20, 4) == 0x0706_4B50 {
                let block = number(tail, i - 20 + 8, 8) - start
                guard block >= 0, number(tail, block, 4) == 0x0606_4B50 else { return nil }
                size = number(tail, block + 40, 8)
                offset = number(tail, block + 48, 8)
            }
        }
        guard size > 0, offset >= 0, size <= total, offset <= total - size else { return nil }
        return offset..<(offset + size)
    }

    static func entries(table: Data) -> [Entry] {
        var list: [Entry] = []
        var i = 0
        while i + 46 <= table.count, number(table, i, 4) == 0x0201_4B50 {
            let nameLength = number(table, i + 28, 2), extraLength = number(table, i + 30, 2), commentLength = number(table, i + 32, 2)
            var compressed = number(table, i + 20, 4), size = number(table, i + 24, 4), offset = number(table, i + 42, 4)
            let nameStart = i + 46, extraStart = nameStart + nameLength
            guard extraStart + extraLength <= table.count else { break }
            let name = String(decoding: table[(table.startIndex + nameStart)..<(table.startIndex + extraStart)], as: UTF8.self)
            // Zip64 : valeurs manquantes, dans cet ordre.
            var e = extraStart
            while e + 4 <= extraStart + extraLength {
                let length = number(table, e + 2, 2)
                if number(table, e, 2) == 1 {
                    var v = e + 4
                    if size == 0xFFFF_FFFF { size = number(table, v, 8); v += 8 }
                    if compressed == 0xFFFF_FFFF { compressed = number(table, v, 8); v += 8 }
                    if offset == 0xFFFF_FFFF { offset = number(table, v, 8) }
                }
                e += 4 + length
            }
            list.append(Entry(name: name, offset: offset, compressed: compressed, size: size))
            i = extraStart + extraLength + commentLength
        }
        return list
    }

    /// Fiche de l'app et ses deux plus grandes icônes PNG.
    static func useful(_ entries: [Entry]) -> [Entry] {
        guard let info = entries.first(where: { $0.name.hasPrefix("Payload/") && $0.name.hasSuffix(".app/Info.plist") && $0.name.filter { $0 == "/" }.count == 2 }) else { return [] }
        let folder = info.name.dropLast("Info.plist".count)
        let icons = entries.filter { entry in
            guard entry.name.hasPrefix(folder), entry.size < entryLimit else { return false }
            let file = entry.name.dropFirst(folder.count).lowercased()
            return !file.contains("/") && file.hasSuffix(".png") && file.contains("icon")
        }
        return [info] + icons.sorted { $0.size > $1.size }.prefix(2)
    }

    /// Morceaux à recopier à leur place dans un fichier vide de la même taille : on obtient une
    /// IPA « à trous », que le lecteur normal sait lire.
    static func pieces(tail: Data, total: Int, fetch: (Range<Int>) async throws -> Data) async throws -> [Piece] {
        guard let range = table(tail: tail, total: total) else { throw Problem.unreadable }
        let start = total - tail.count
        var pieces = [Piece(offset: start, data: tail)]
        let table: Data
        if range.lowerBound >= start {
            table = tail.subdata(in: (tail.startIndex + range.lowerBound - start)..<(tail.startIndex + range.upperBound - start))
        } else {
            guard range.count <= tableLimit else { throw Problem.tooBig }
            table = try await fetch(range)
            guard table.count == range.count else { throw Problem.unreadable }
            pieces.append(Piece(offset: range.lowerBound, data: table))
        }
        let all = entries(table: table)
        let wanted = useful(all)
        guard !wanted.isEmpty else { throw Problem.unreadable }
        let offsets = all.map(\.offset).sorted() + [range.lowerBound]
        for entry in wanted {
            // Un fichier s'arrête au plus tard où commence le suivant.
            let end = offsets.first { $0 > entry.offset } ?? range.lowerBound
            guard entry.offset >= 0, entry.offset < end, end - entry.offset <= entryLimit + 70_000 else { continue }
            pieces.append(Piece(offset: entry.offset, data: try await fetch(entry.offset..<end)))
        }
        return pieces
    }
}
