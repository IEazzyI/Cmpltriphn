import Foundation
import CryptoKit
import Darwin

@main struct PortChecks {
    static func main() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:tmp) }
        let input = tmp.appendingPathComponent("Demo")
        let out = tmp.appendingPathComponent("games")
        try fm.createDirectory(at:input,withIntermediateDirectories:true)
        let exe = input.appendingPathComponent("Demo.nro")
        var d = Data(count:12288)
        func word(_ o: Int,_ x: Int) {
            for i in 0..<4 { d[o+i] = UInt8(truncatingIfNeeded:x >> (8*i)) }
        }
        d.replaceSubrange(16..<20,with:"NRO0".utf8)
        word(24,12288)
        for i in 0...2 { word(32+i*8,i*4096); word(36+i*8,4096) }
        try d.write(to:exe)
        let payload = Data("NX-test-file".utf8)
        try payload.write(to:input.appendingPathComponent("resource.bin"))
        let result = try ForgePort.prepare(input,target:out)
        precondition(result?.archive.pathExtension == "nup")
        precondition(result?.resourceCount == 1 && result?.resourceBytes == Int64(payload.count))
        let reused = try ForgePort.prepare(input,target:out)
        precondition(reused == result)
        let files = try fm.contentsOfDirectory(at:out,includingPropertiesForKeys:nil)
        precondition(files.count == 1 && files[0].pathExtension == "nup")
        if let fixture = ProcessInfo.processInfo.environment["FORGE_NUP_FIXTURE"] {
            try fm.copyItem(at: files[0], to: URL(fileURLWithPath: fixture))
            return
        }
        let bytes = try Data(contentsOf:files[0])
        func read(_ p:Int) -> Int { (0..<4).reduce(0) { $0 | Int(bytes[p+$1]) << (8*$1) } }
        precondition(bytes.prefix(4) == Data([78,85,80,1]) && read(64) == bytes.count)
        let toc = bytes.subdata(in:128..<128+read(16))
        precondition(Data(SHA256.hash(data:toc)) == bytes.subdata(in:24..<56))
        precondition(read(128+16) == 3 && read(128+8) == 3)
        for i in 0..<3 {
            let p = 128+112+3*24+i*80
            let start = read(p+16)
            let data = bytes.subdata(in:start..<start+read(p+8))
            precondition(Data(SHA256.hash(data:data)) == bytes.subdata(in:p+32..<p+64))
            if i == 0 { precondition(data == d) }
            if i == 2 { precondition(data == payload) }
        }
        // Importing one NRO file must retain its adjacent game data,
        // without pulling in random sibling files or another executable.
        let standalone = tmp.appendingPathComponent("Standalone")
        let resources = standalone.appendingPathComponent("assets")
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        let selectedNRO = standalone.appendingPathComponent("Solo.nro")
        try d.write(to: selectedNRO)
        try payload.write(to: standalone.appendingPathComponent("resource.bin"))
        try payload.write(to: resources.appendingPathComponent("texture.dat"))
        try payload.write(to: standalone.appendingPathComponent("unrelated.txt"))
        try d.write(to: standalone.appendingPathComponent("Other.nro"))
        let single = try ForgePort.prepare(selectedNRO, target: out)
        precondition(single?.resourceCount == 2 && single?.resourceBytes == Int64(payload.count * 2))
        let singlePaths = try resourcePaths(single!.archive)
        precondition(singlePaths == Set(["resource.bin", "assets/texture.dat"]))
        let renamed = tmp.appendingPathComponent("Renamed")
        try fm.createDirectory(at: renamed, withIntermediateDirectories: true)
        let binary = renamed.appendingPathComponent("app.bin")
        try d.write(to: binary)
        precondition(ForgePort.isPort(binary))
        let direct = try ForgePort.prepare(binary, target: out)
        precondition(direct?.archive.pathExtension == "nup")
        let registry = renamed.appendingPathComponent("romfs/.nrr")
        try fm.createDirectory(at: registry, withIntermediateDirectories: true)
        try payload.write(to: registry.appendingPathComponent("module.nrr"))
        try payload.write(to: renamed.appendingPathComponent(".DS_Store"))
        let auto = try ForgePort.prepare(renamed, target: out)
        precondition(auto?.resourceCount == 1 && auto?.resourceBytes == Int64(payload.count))
        let mislabeled = tmp.appendingPathComponent("Uncompressed.nro.zst")
        var aset = Data(count: 56)
        aset.replaceSubrange(0..<4, with: "ASET".utf8)
        aset[8] = 56
        aset[16] = UInt8(payload.count)
        try (d + aset + payload).write(to: mislabeled)
        let embedded = try ForgePort.prepare(mislabeled, target: out)
        precondition(embedded?.archive.lastPathComponent.hasPrefix("Uncompressed [") == true)
        let sd = tmp.appendingPathComponent("SD")
        let home = sd.appendingPathComponent("switch/Port")
        for folder in ["assets", "romfs", "saves", "more/Other", "documents"] {
            try fm.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try d.write(to: home.appendingPathComponent("Main.NRO"))
        try d.write(to: home.appendingPathComponent("more/Other/demo.bin"))
        try d.write(to: home.appendingPathComponent("romfs/module.nro"))
        try d.write(to: home.appendingPathComponent("saves/old.nro"))
        try Data("sdmc:/switch/Port/main.nro\0".utf8).write(to: sd.appendingPathComponent("nextNroPath"))
        for file in ["prod.keys", "Test.NSP", "more/Other/game.pak", "assets/a.png", "game.pak", "documents/note.txt"] {
            try payload.write(to: home.appendingPathComponent(file))
        }
        try fm.createSymbolicLink(at: home.appendingPathComponent("link.nro"), withDestinationURL: exe)
        let list = try ForgePort.discover(sd, target: out)
        let game = "switch/Port/Main.NRO"
        precondition(list.paths.sorted() == [game, "switch/Port/Test.NSP", "switch/Port/more/Other/demo.bin"])
        precondition(ForgePort.matches(list.paths, hint: list.hint) == [game])
        precondition(ForgePort.matches(list.paths, hint: "../Main.NRO").isEmpty)
        precondition(ForgePort.matches(["One/main.nro", "Two/main.nro"], hint: "switch/main.nro").count == 2)
        let narrow = try ForgePort.prepare(sd, target: out, selected: game, search: true)
        precondition(narrow?.resourceCount == 3 && narrow?.resourceBytes == Int64(d.count + 2 * payload.count))
        let broad = try ForgePort.prepare(sd, target: out, selected: game, search: true, resources: .nearby)
        precondition(broad?.resourceCount == 4)
        let image = try ForgePort.prepare(sd, target: out, selected: "switch/Port/Test.NSP", search: true)
        let imageBytes = try Data(contentsOf: image!.archive)
        precondition(imageBytes == payload)
        do {
            _ = try ForgePort.prepare(sd, target: out, selected: "switch/Port/Test.NSP", search: true)
            fatalError("must not overwrite an existing image")
        } catch is ForgePort.Problem {}
        let appCache = out.appendingPathComponent("05F015707B4D8000")
        try fm.createDirectory(at: appCache, withIntermediateDirectories: true)
        try payload.write(to: appCache.appendingPathComponent("settings.tsv"))
        try d.write(to: appCache.appendingPathComponent("cache.nro"))
        let local = try ForgePort.discover(out, target: out)
        precondition(!local.paths.contains(where: { $0.contains("cache.nro") }))
        print("NRO discovery, resources and forwarder matching passed")
        try nestedGames(tmp, d, payload)
        try wrappedPorts(tmp, d, payload)
        try largeFolder(tmp, d, payload)
        let second = input.appendingPathComponent("Second.NRO")
        try d.write(to: second)
        let nested = input.appendingPathComponent("Nested")
        let romfs = input.appendingPathComponent("romfs")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.createDirectory(at: romfs, withIntermediateDirectories: true)
        try d.write(to: nested.appendingPathComponent("Third.nro"))
        try payload.write(to: nested.appendingPathComponent("private.bin"))
        try payload.write(to: romfs.appendingPathComponent("module.nro"))
        do {
            _ = try ForgePort.prepare(input, target: out)
            fatalError("expected a choice")
        } catch let request as ForgePort.Selection {
            precondition(request.paths == ["Demo.nro", "Nested/Third.nro", "Second.NRO"])
        }
        let chosen = try ForgePort.prepare(input, target: out, selected: "Second.NRO")
        precondition(chosen?.resourceCount == 2 && chosen?.resourceBytes == Int64(2 * payload.count))
        let nestedGame = try ForgePort.prepare(input, target: out, selected: "Nested/Third.nro")
        precondition(nestedGame?.resourceCount == 1)
        try fm.removeItem(at: second)
        do {
            _ = try ForgePort.prepare(input, target: out, selected: "Second.NRO")
            fatalError("missing selection must not pick another game")
        } catch is ForgePort.Problem {}
        for ext in ["nrolz", "snro", "nro.szs", "nro.zs", "nro.zst"] {
            let packed = tmp.appendingPathComponent("Invalid." + ext)
            precondition(ForgePort.isPort(packed))
            try payload.write(to: packed)
            do { _ = try ForgePort.prepare(packed, target: out); fatalError("bad wrapper") }
            catch is ForgePort.Problem {}
        }
        word(28, 3)
        try d.write(to: exe)
        do { _ = try ForgePort.prepare(exe, target: out); fatalError("missing NRA0") }
        catch is ForgePort.Problem {}
        word(28, 0)
        word(24,4096)
        try d.write(to:exe)
        do { _ = try ForgePort.prepare(exe,target:out); fatalError("invalid size") }
        catch is ForgePort.Problem {}
        let other = try ForgePort.prepare(input.appendingPathComponent("resource.bin"),target:out)
        precondition(other == nil)
        print("Port import checks passed")
    }

    static func wrappedPorts(_ tmp: URL, _ exe: Data, _ data: Data) throws {
        let root = tmp.appendingPathComponent("source/games", isDirectory: true)
        func put(_ path: String, _ bytes: Data) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
        }
        let launcher = "Demo 2/Demo2-forwarder.nsp"
        let game = "Demo 2/switch/p2mem/start.nro"
        try put(launcher, data)
        try put("Demo 2/p2mem/data/level.pak", data + data)
        try put("Demo 2/switch/p2mem/assets/config.bin", data)
        try put("Demo 2/switch/p2mem/romfs/models/body.dat", data)
        try put("Demo 2/switch/p2mem/saves/user.bin", data)
        try put("Demo 2/prod.keys", data)
        let missing = try ForgePort.discover(root, target: root)
        precondition(missing.ports.isEmpty && missing.loose.count == 3 && missing.images.count == 1)
        try put(game, exe)
        try put("Demo 1/switch/p1/start.nro", exe)
        try put("Demo 1/data/omit.pak", data)
        try put("Demo 1/Demo2-forwarder.nsp", data)
        let found = try ForgePort.discover(root, target: root)
        precondition(found.suggestedPorts(hint: nil, launcher: launcher) == [game])
        precondition(found.suggestedPorts(hint: "sdmc:/switch/p2mem/start.nro", launcher: nil) == [game])
        precondition(found.loose.count == 4 && found.portPaths.count == 2 && found.images.count == 2)
        let summary = try ForgePort.preview(root, target: root, selected: game, resources: .package)
        precondition(summary.count == 3 && summary.bytes == Int64(data.count * 4))
        precondition(summary.largest == "p2mem/data/level.pak")
        let receipt = try ForgePort.prepare(root, target: root, selected: game, search: true)!
        precondition(receipt.resourceCount == summary.count && receipt.resourceBytes == summary.bytes)
        let paths = try resourcePaths(receipt.archive)
        precondition(paths == Set(["switch/p2mem/assets/config.bin", "models/body.dat", "p2mem/data/level.pak"]))
        let direct = try ForgePort.prepare(root.appendingPathComponent(game), target: root)
        precondition(direct == receipt)
        let nearby = try ForgePort.preview(root, target: root, selected: game, resources: .nearby)
        precondition(nearby.count == 2)
        print("Forwarder lookup, nested port preview and isolated NUP resources passed")
    }

    static func largeFolder(_ tmp: URL, _ exe: Data, _ data: Data) throws {
        let fm = FileManager.default
        let root = tmp.appendingPathComponent("stress/games", isDirectory: true)
        let source = root.appendingPathComponent("Example Port", isDirectory: true)
        let game = "Example Port/switch/Port/demo.nro"
        let assets = source.appendingPathComponent("switch/Port/data", isDirectory: true)
        try fm.createDirectory(at: assets, withIntermediateDirectories: true)
        try data.write(to: source.appendingPathComponent("launcher.nsp"))
        try exe.write(to: root.appendingPathComponent(game))
        precondition(!ForgePort.isInstalledDirectory(source))
        let installed = root.appendingPathComponent("0100123456789000", isDirectory: true)
        try fm.createDirectory(at: installed, withIntermediateDirectories: true)
        precondition(!ForgePort.isInstalledDirectory(installed))
        try data.write(to: installed.appendingPathComponent("name.txt"))
        precondition(ForgePort.isInstalledDirectory(installed))
        let count = 2048
        for i in 0..<count {
            try autoreleasepool { try data.write(to: assets.appendingPathComponent(String(i) + ".bin")) }
        }
        let large = assets.appendingPathComponent("large.pak")
        let size = 384 * 1024 * 1024
        try data.write(to: large)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
        func peak() -> Int64 {
            var usage = rusage()
            precondition(getrusage(RUSAGE_SELF, &usage) == 0)
            return Int64(usage.ru_maxrss)
        }
        let before = peak()
        let list = try ForgePort.discover(root, target: root)
        precondition(list.ports.count == 1 && list.paths.contains(game) && list.nestedImages.count == 1)
        let result = try ForgePort.prepare(root, target: root, selected: game, search: true)!
        let growth = peak() - before
        precondition(result.resourceCount == count + 1 && result.resourceBytes == Int64(size + count * data.count))
        precondition(growth < 128 * 1024 * 1024, "Peak RSS grew by \(growth) bytes")
        precondition(fm.fileExists(atPath: large.path) && fm.fileExists(atPath: root.appendingPathComponent(game).path))
        print("Folder memory check passed: 2048 small files + 384 MiB asset, peak RSS increase \(growth) bytes")
    }

    static func nestedGames(_ tmp: URL, _ exe: Data, _ data: Data) throws {
        let fm = FileManager.default
        let root = tmp.appendingPathComponent("Documents/games", isDirectory: true)
        func put(_ path: String, _ bytes: Data) throws {
            let dest = root.appendingPathComponent(path)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: dest)
        }
        let game = "switch/Pack/bin/arm64/port.nro"
        let image = "collections/2026/game/base.nsp"
        let deep = String(repeating: "d/", count: 68)
        try put(game, exe)
        try put(image, data)
        try put("collections/2027/game/base.nsp", data)
        try put("switch/Pack/bin/arm64/data/a.bin", data)
        try put("switch/Pack/extra/config.txt", data)
        try put("content/levels/large/a.bin", data)
        try put("root.cfg", data)
        try put(deep + "x.bin", data)
        try put("switch/Pack/romfs/models/p.dat", data)
        try put("Other/app.nro", exe)
        try put("Other/omit.dat", data)
        try put("0100123456789000/loose/other.nro", exe)
        try put("0100ABCDABCD0000/settings.tsv", data)
        try put("0100ABCDABCD0000/cache/skip.nro", exe)
        try put("secrets/prod.keys", data)
        let found = try ForgePort.discover(root, target: root)
        precondition(found.ports.count == 3 && found.nestedImages.count == 2)
        let kept = try ForgePort.prepare(root, target: root, selected: image, search: true)
        let source = root.appendingPathComponent(image)
        let expected = try fm.attributesOfItem(atPath: source.path)
        let actual = try fm.attributesOfItem(atPath: kept!.archive.path)
        precondition(expected[.systemFileNumber] != nil &&
                     expected[.systemFileNumber] as? NSNumber == actual[.systemFileNumber] as? NSNumber,
                     "Expected the original file at \(source.path), got \(kept!.archive.path)")
        precondition(ForgePort.isInsideGames(kept!.archive, target: root))
        precondition(!fm.fileExists(atPath: root.appendingPathComponent("base.nsp").path))
        let receipt = try ForgePort.prepare(root, target: root, selected: game, search: true)!
        precondition(receipt.resourceCount == 6 && receipt.resourceBytes == Int64(6 * data.count))
        let paths = try resourcePaths(receipt.archive)
        precondition(paths == Set(["switch/Pack/bin/arm64/data/a.bin", "switch/Pack/extra/config.txt",
                                   "content/levels/large/a.bin", "root.cfg", deep + "x.bin", "models/p.dat"]))
        let again = try ForgePort.prepare(root, target: root, selected: game, search: true)
        precondition(again == receipt)
        let direct = try ForgePort.prepare(root.appendingPathComponent(game), target: root)
        precondition(direct == receipt)
        let nearby = try ForgePort.prepare(root, target: root, selected: game, search: true, resources: .nearby)
        precondition(nearby?.resourceCount == 1)
        let original = try Data(contentsOf: root.appendingPathComponent(game))
        precondition(original == exe)
        print("Recursive games folder, relative paths and in-place images passed")
    }

    // Walk the actual NUP directory records so flattening cannot pass by count alone.
    static func resourcePaths(_ archive: URL) throws -> Set<String> {
        let bytes = try Data(contentsOf: archive)
        func word(_ offset: Int) -> Int {
            (0..<4).reduce(0) { $0 | Int(bytes[128 + offset + $1]) << (8 * $1) }
        }
        let dirs = word(8), fileBase = 112 + dirs * 24
        let slots = fileBase + word(16) * 80
        func name(_ record: Int) -> String {
            let start = 128 + word(24) + word(record)
            return String(decoding: bytes[start..<(start + word(record + 4))], as: UTF8.self)
        }
        var paths = Set<String>()
        var pending = [(2, "")]
        while let (idx, prefix) = pending.popLast() {
            let record = 112 + idx * 24
            for i in 0..<word(record + 12) {
                let item = word(slots + (word(record + 8) + i) * 4)
                if item < dirs {
                    pending.append((item, prefix + name(112 + item * 24) + "/"))
                } else {
                    paths.insert(prefix + name(fileBase + (item - dirs) * 80))
                }
            }
        }
        return paths
    }
}
