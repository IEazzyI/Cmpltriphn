import Foundation

@main
struct ButtonChecks {
    static func main() throws {
        typealias B = ForgeButtons
        typealias T = TouchLayoutLogic
        let suite = "buttons-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["L0": [0.25, 0.35]], forKey: B.profile("legacy"))
        var layout = B.read("legacy", defaults: defaults)
        let wide = CGSize(width: 932, height: 430)
        let tall = CGSize(width: 430, height: 932)
        let base = T.placed(T.Screen(size: wide), scale: 1, stick: nil)
        precondition(layout.move(0, base, wide) == T.Move(dx: 0.25, dy: 0.35))
        precondition(B.names.count == 16)
        for size in [wide, tall] {
            let set = T.set(for: size)
            let g = T.placed(T.Screen(size: size), scale: 1, stick: nil)
            for id in B.names.indices {
                var edits = B()
                let origin = B.base(id, g)
                precondition(edits.hit(CGPoint(x: origin.midX, y: origin.midY), g, size) == id)
                edits.update(id, T.Move(dx: 0.5, dy: 0.5, scale: 1.25), set)
                let new = edits.frame(id, g, size)
                precondition(abs(new.width - 1.25 * origin.width) < 0.001)
                precondition(edits.hit(CGPoint(x: size.width/2, y: size.height/2), g, size) == id)
                for other in 0...B.stick where other != id {
                    precondition(edits.frame(other, g, size) == B.base(other, g))
                }
                precondition(edits.values.count == 1)
                edits.update(id, T.Move(dx: 2, dy: -1, scale: 9), set)
                let edge = edits.frame(id, g, size)
                precondition(edge.minY == 0 && abs(edge.maxX-size.width) < 0.001)
            }
        }
        layout.update(0, T.Move(dx: 0.6, dy: 0.7, scale: 0.8), 1)
        layout.save("game", asDefault: true, defaults: defaults)
        precondition(B.read("other", defaults: defaults).values == layout.values)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try layout.export(to: folder)
        B.importIfNeeded("player", directory: folder, defaults: defaults)
        let player = B.read("player", defaults: defaults)
        precondition(player.values["P0"] == [0.6, 0.7, 0.8] && player.values["L0"] == [0.25, 0.35, 1])
        layout.reset(0)
        try layout.export(to: folder)
        B.importIfNeeded("player", directory: folder, defaults: defaults)
        precondition(B.read("player", defaults: defaults).values == player.values)
        layout.save("game", asDefault: false, defaults: defaults)
        precondition(B.read("game", defaults: defaults).values == ["P0": [0.6, 0.7, 0.8]])
        precondition(B.read("legacy", defaults: defaults).values == ["L0": [0.25, 0.35]])
        print("16 independent button positions, sizes, rotation and profile checks passed")
    }
}
