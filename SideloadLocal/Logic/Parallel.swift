import Foundation

/// Lance `work` pour tous les éléments en même temps et rend les résultats dans l'ordre.
///
/// Remplace `withTaskGroup` : compilé avec Xcode 26.6, il libérait le groupe avant la fin de ses
/// tâches et l'app se fermait 0,4 s après l'ouverture (version 3.4.0). Ne pas y revenir sans
/// vérifier avec simulateur.sh.
func inParallel<Item, Value>(_ items: [Item], _ work: @escaping @Sendable (Item) async -> Value) async -> [(Item, Value)] {
    let tasks = items.map { item in Task { await work(item) } }
    var results: [(Item, Value)] = []
    for (item, task) in zip(items, tasks) { results.append((item, await task.value)) }
    return results
}
