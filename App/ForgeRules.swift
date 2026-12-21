import Foundation

enum ForgeRules {
    enum ImageMode: Equatable {
        case stored, materialize, reference, unknown
        init(_ kind: String) {
            switch kind {
            case "full": self = .stored
            case "descriptor2": self = .materialize
            case "descriptor1": self = .reference
            default: self = .unknown
            }
        }
    }

    enum Receipt: Equatable {
        case complete, externalData, missingShaders, mismatch, unreadable
    }

    // A file with the expected name is insufficient. Check the player's own manifest,
    // including sparse add-ons, before advertising that all game data is in the IPA.
    static func inspect(_ manifest: [String: String]?, expected: String) -> Receipt {
        guard let m = manifest, let title = m["title_id"], !title.isEmpty, !expected.isEmpty else { return .unreadable }
        guard title.caseInsensitiveCompare(expected) == .orderedSame else { return .mismatch }
        guard m["romfs"] == "full", (m["aoc_sparse"] ?? "").isEmpty,
              (m["containers"] ?? "").isEmpty else { return .externalData }
        guard m["shaders"] == "present" else { return .missingShaders }
        return .complete
    }

    static func fraction(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0
    }

    static func enoughSpace(free: Int64, needed: Int64) -> Bool {
        let reserve: Int64 = 64 << 20
        return needed > 0 && free >= reserve && free - reserve >= needed
    }

    static func thermal(_ value: Int) -> String {
        switch value {
        case 0: "Норма"
        case 1: "Тёплый"
        case 2: "Горячий"
        case 3: "Перегрев"
        default: "Нет данных"
        }
    }

    enum InputError: Error { case size }
    static func boundedRead(_ url: URL, limit: Int = 262_144) throws -> Data {
        let f = try FileHandle(forReadingFrom: url)
        defer { try? f.close() }
        var data = Data()
        while data.count <= limit {
            guard let chunk = try f.read(upToCount: limit + 1 - data.count), !chunk.isEmpty else { break }
            data.append(chunk)
        }
        guard !data.isEmpty && data.count <= limit else { throw InputError.size }
        return data
    }
}

struct ForgeRange {
    let chips: ClosedRange<Int>
    let systems: ClosedRange<Int>
    init(_ a: Int, _ b: Int, _ x: Int, _ y: Int) {
        chips = min(a,b)...max(a,b)
        systems = min(x,y)...max(x,y)
    }
    var supported: Bool { chips.lowerBound >= 14 && systems.lowerBound >= 26 }
    var summary: String {
        func label(_ r: ClosedRange<Int>, _ prefix: String) -> String {
            let first = prefix + String(r.lowerBound)
            return r.lowerBound == r.upperBound ? first : first + "–" + prefix + String(r.upperBound)
        }
        return label(chips, "A") + " · " + label(systems, "iOS ")
    }
}

enum ClassicTarget: String {
    case ios16 = "16.1"
    case ios17 = "17.0"
    static let title = "0100535012974000"
    var folder: String { "Classic-" + rawValue }

    static func resolve(_ range: ForgeRange) -> ClassicTarget? {
        switch range.systems.lowerBound {
        case 16: return .ios16
        case 17 where range.chips.lowerBound > 11: return .ios17
        default: return nil
        }
    }
}
