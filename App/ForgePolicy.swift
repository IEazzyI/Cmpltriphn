import Foundation

/// A missing file means an unrestricted (including legacy) export. An empty
/// allowlist or an unreadable policy in a player never grants write access.
struct ForgePolicy: Equatable, Codable {
    static let filename = "forge_editable.json"
    let editable: Set<String>
    static let aliases = ["live_shaders": "DM_LIVE_SHADERS", "present_snap": "low_latency",
                          "pso_nowait_ms": "pso_nowait", "qos_map": "coolboost"]

    func allows(_ key: String) -> Bool {
        editable.contains(Self.aliases[key] ?? key)
    }

    static func read(_ folder: URL) -> Self? {
        let url = folder.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return (try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url))) ?? Self(editable: [])
    }

    static func write(_ policy: Self?, to folder: URL) throws {
        let file = folder.appendingPathComponent(filename)
        if let policy {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(policy).write(to: file, options: .atomic)
        } else if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    // On reinstall keep only explicit player choices for unlocked keys.
    // An absent locked value must revert to the author's profile default.
    func merged(author: String, player: String) -> String {
        func fields(_ text: String) -> [(String, String)] {
            text.split(separator: "\n").compactMap { line in
                let pair = line.split(separator: "\t", maxSplits: 1)
                guard pair.count == 2, !line.hasPrefix("#") else { return nil }
                let key = pair[0].trimmingCharacters(in: .whitespaces)
                return (Self.aliases[key] == "DM_LIVE_SHADERS" ? "DM_LIVE_SHADERS" : key, String(line))
            }
        }
        let kept = fields(player).filter { allows($0.0) }
        let overridden = Set(kept.map { $0.0 })
        let rows = fields(author).filter { !overridden.contains($0.0) } + kept
        return rows.map { $0.1 + "\n" }.joined()
    }
}
