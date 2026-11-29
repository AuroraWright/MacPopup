// What was chosen for each game, by the path of its exe in Windows, in <data>/games.json:
//   {"C:\\…\\Game.exe": {"mode": "luna", "threads": […], "hookCodes": […]}, …}
// so that hooking it again picks the same.

import Foundation

final class Games {
    let file: String
    /// games.json as last read, by its modification time: read again only once it changes (the state is made up to 10
    /// times a second).
    private var cached: (modified: Date, games: [String: Any])?

    init(directory: String) {
        file = directory + "/games.json"
    }

    /// Every game's entry, by path.
    func all() -> [String: Any] {
        let modified = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
        if let cached, cached.modified == modified { return cached.games }
        let data = FileManager.default.contents(atPath: file)
        let games = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
        cached = modified.map { ($0, games) }
        return games
    }

    /// The games chosen before, by path.
    var paths: Set<String> { Set(all().keys) }

    func entry(_ path: String) -> [String: Any] {
        all()[path] as? [String: Any] ?? [:]
    }

    func update(_ path: String, _ change: (inout [String: Any]) -> Void) {
        var games = all()
        var entry = games[path] as? [String: Any] ?? [:]
        change(&entry)
        games[path] = entry
        guard let json = try? JSONSerialization.data(withJSONObject: games, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return }
        try? FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: file, contents: json)
    }
}
