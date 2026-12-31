import Foundation

/// Button IDs match the host's bit positions. The stick stays in touch_layout.json.
/// Preserve the previous editor's two-number centres and add an optional scale.
struct ForgeButtons {
    typealias T = TouchLayoutLogic
    static let names = ["A", "B", "X", "Y", "L3", "R3", "L", "R", "ZL", "ZR", "+", "−", "←", "↑", "→", "↓", "Меню", "Панель"]
    static let gear = 16, drawer = 17, stick = 18
    static let palette = [0xffffff, 0x5bdbff, 0x55efa9, 0xffc04d, 0xff7979, 0xbf95ff]
    static func tintSlot(_ id: Int, _ set: Int) -> String { "color" + slot(id, set) }
    func tint(_ id: Int, _ set: Int) -> Int {
        guard let v = values[Self.tintSlot(id, set)]?.first, v >= 0, v < Double(Self.palette.count) else { return 0 }
        return Int(v)
    }
    mutating func color(_ i: Int, for id: Int, _ set: Int) {
        guard Self.names.indices.contains(id), Self.palette.indices.contains(i) else { return }
        values[Self.tintSlot(id, set)] = i == 0 ? nil : [Double(i)]
    }
    static let fallback = "ForgeControls.defaultButtons"
    static func profile(_ id: String) -> String { "ForgeControls." + id }
    var values: [String: [Double]] = [:]

    static func file(_ directory: URL) -> URL { directory.appendingPathComponent("forge_buttons.json") }

    // Seed a newly installed player from the exported game. Keep edits on this phone
    // when a new IPA with the same bundle ID is installed over the previous one.
    static func importIfNeeded(_ id: String, directory: URL, defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: profile(id)) == nil,
              let data = try? Data(contentsOf: file(directory)), data.count <= 8192,
              let raw = try? JSONDecoder().decode([String: [Double]].self, from: data) else { return }
        var imported = Self()
        for set in 0...1 {
            for key in names.indices {
                imported.color(Self(values: raw).tint(key, set), for: key, set)
                guard let xy = raw[slot(key, set)], xy.count == 2 || xy.count == 3 else { continue }
                imported.update(key, T.Move(dx: xy[0], dy: xy[1], scale: xy.count == 3 ? xy[2] : 1), set)
            }
        }
        imported.save(id, asDefault: false, defaults: defaults)
    }

    func export(to directory: URL) throws {
        try JSONEncoder().encode(values).write(to: Self.file(directory), options: .atomic)
    }

    static func read(_ id: String, defaults: UserDefaults = .standard) -> Self {
        let saved = defaults.dictionary(forKey: profile(id)) ?? defaults.dictionary(forKey: fallback)
        return Self(values: saved as? [String: [Double]] ?? [:])
    }

    func save(_ id: String, asDefault: Bool, defaults: UserDefaults = .standard) {
        defaults.set(values, forKey: Self.profile(id))
        if asDefault { defaults.set(values, forKey: Self.fallback) }
    }

    private static func slot(_ id: Int, _ set: Int) -> String { (set == 0 ? "L" : "P") + String(id) }

    mutating func reset(_ set: Int) {
        for id in Self.names.indices {
            values.removeValue(forKey: Self.slot(id, set))
            values.removeValue(forKey: Self.tintSlot(id, set))
        }
    }

    static func base(_ id: Int, _ g: T.Geo) -> CGRect {
        func circle(_ p: CGPoint, _ r: CGFloat) -> CGRect {
            CGRect(x: p.x-r, y: p.y-r, width: 2*r, height: 2*r)
        }
        switch id {
        case 0...3: return circle(g.faceKey[id], g.faceR)
        case 4...5: return circle(g.click[id-4], g.clickR)
        case 6...9:
            let i = [1, 3, 0, 2][id-6]
            return circle(g.drop[i], g.dropR[i])
        case 10, 11: return g.pill[11-id]
        case 12...15:
            let r = g.dpadR, w = r * 17/48, inner = r * 11/48
            let x = g.dpad.x, y = g.dpad.y
            switch id {
            case 12: return CGRect(x: x-r, y: y-w, width: r-inner, height: 2*w)
            case 13: return CGRect(x: x-w, y: y-r, width: 2*w, height: r-inner)
            case 14: return CGRect(x: x+inner, y: y-w, width: r-inner, height: 2*w)
            default: return CGRect(x: x-w, y: y+inner, width: 2*w, height: r-inner)
            }
        case gear: return circle(g.swap, g.swapR)
        case drawer: return CGRect(x: g.swap.x - 22, y: g.swap.y + g.swapR + 8, width: 44, height: 28)
        default: return circle(g.stick, g.stickR)
        }
    }

    func move(_ id: Int, _ g: T.Geo, _ size: CGSize) -> T.Move {
        let box = Self.base(id, g)
        let xy = values[Self.slot(id, T.set(for: size))] ?? []
        guard xy.count >= 2, xy.allSatisfy({ $0.isFinite }) else {
            return T.Move(dx: box.midX / max(1, size.width), dy: box.midY / max(1, size.height))
        }
        return T.Move(dx: xy[0], dy: xy[1], scale: xy.count < 3 ? 1 : T.clamp(xy[2], T.scaleMin, T.scaleMax))
    }

    mutating func update(_ id: Int, _ move: T.Move, _ set: Int) {
        guard Self.names.indices.contains(id) else { return }
        values[Self.slot(id, set)] = [T.clamp(move.dx, 0, 1), T.clamp(move.dy, 0, 1),
                                      T.clamp(move.scale, T.scaleMin, T.scaleMax)]
    }

    func frame(_ id: Int, _ g: T.Geo, _ size: CGSize) -> CGRect {
        var r = rawFrame(id, g, size)
        guard id == Self.drawer else { return r }
        let gear = rawFrame(Self.gear, g, size)
        if r.intersects(gear.insetBy(dx: -4, dy: -4)) {
            r.origin.x = max(0, min(size.width-r.width, gear.midX - r.width/2))
            r.origin.y = gear.maxY + 8 + r.height <= size.height ? gear.maxY + 8 : gear.minY - 8 - r.height
        }
        return r
    }

    private func rawFrame(_ id: Int, _ g: T.Geo, _ size: CGSize) -> CGRect {
        let box = Self.base(id, g)
        guard id != Self.stick, values[Self.slot(id, T.set(for: size))] != nil else { return box }
        let m = move(id, g, size)
        let w = box.width * m.scale, h = box.height * m.scale
        return CGRect(x: max(0, min(size.width-w, m.dx * size.width - w/2)),
                      y: max(0, min(size.height-h, m.dy * size.height - h/2)), width: w, height: h)
    }

    func hit(_ p: CGPoint, _ g: T.Geo, _ size: CGSize) -> Int? {
        var best: Int?
        var distance = CGFloat.infinity
        for id in Self.names.indices {
            let r = frame(id, g, size)
            guard r.insetBy(dx: -4, dy: -4).contains(p) else { continue }
            let d = hypot(p.x-r.midX, p.y-r.midY)
            if d < distance { distance = d; best = id }
        }
        if best == nil && hypot(p.x-g.stick.x, p.y-g.stick.y) <= g.stickR { return Self.stick }
        return best
    }
}
