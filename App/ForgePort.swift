import Foundation
import CryptoKit
import Darwin
import os

// A local, single-package NUP v1. Only the front end changes. No code runs during import.
private extension Data {
    func number(_ p: Int, _ n: Int = 4) throws -> Int {
        guard p >= 0, p <= count - n else { throw ForgePort.bad }
        var x: UInt64 = 0
        for i in 0..<n { x |= UInt64(self[p+i]) << (i*8) }
        guard x <= UInt64(Int.max) else { throw ForgePort.bad }
        return Int(x)
    }
    mutating func put(_ p: Int, _ x: Int, _ n: Int = 4) {
        for i in 0..<n { self[p+i] = UInt8(truncatingIfNeeded: x >> (i*8)) }
    }
    mutating func set(_ p: Int, _ d: Data) { replaceSubrange(p..<(p+d.count), with: d) }
}

enum ForgePort {
    // The dashboard, document picker and search sheet can all request work
    // when Files hands focus back to the app. Run one traversal at a time.
    actor Worker {
        func discover(_ url: URL, target: URL) throws -> Index {
            try Task.checkCancellation()
            return try ForgePort.discover(url, target: target)
        }

        func preview(_ url: URL, target: URL, selected: String, resources: ResourceScope) throws -> Inventory {
            try ForgePort.preview(url, target: target, selected: selected, resources: resources)
        }

        func prepare(_ url: URL, target: URL, selected: String? = nil,
                     search: Bool = false, resources: ResourceScope? = nil) throws -> Receipt? {
            try Task.checkCancellation()
            return try ForgePort.prepare(url, target: target, selected: selected, search: search, resources: resources)
        }
    }
    static let worker = Worker()
    static let bufferSize = 256 * 1024

    private static func checkMemory() throws {
        try Task.checkCancellation()
        #if os(iOS)
        if os_proc_available_memory() < 128 * 1024 * 1024 {
            throw Problem("Недостаточно свободной оперативной памяти. Импорт остановлен. Закрой игру или выбери меньшую папку с ресурсами.")
        }
        #endif
    }

    struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
    static let bad = Problem("Повреждён или не поддерживается формат порта.")
    struct Part {
        var url: URL?
        var start: Int
        var length: Int
        var bytes = Data()
        init(_ url: URL) throws {
            let v = try url.resourceValues(forKeys: [.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
            guard v.isRegularFile == true, v.isSymbolicLink != true, let n = v.fileSize, n >= 0 else { throw bad }
            var clean = url
            clean.removeAllCachedResourceValues()
            self.url = clean
            start = 0
            length = n
        }
        init(_ data: Data) { bytes = data; length = data.count; start = 0 }
        func slice(_ p: Int, _ size: Int) throws -> Part {
            guard p >= 0, size >= 0, p <= length - size else { throw bad }
            var r = self
            r.start += p
            r.length = size
            return r
        }
        func read(_ p: Int, _ n: Int) throws -> Data {
            let s = try slice(p,n)
            if n == 0 { return Data() }
            guard let url else { return bytes.subdata(in: s.start..<(s.start+n)) }
            let f = try FileHandle(forReadingFrom: url)
            defer { try? f.close() }
            try f.seek(toOffset: UInt64(s.start))
            guard let d = try f.read(upToCount: n), d.count == n else { throw bad }
            return d
        }
        // Reuse one buffer across the entire package. No autoreleased NSData
        // for each chunk and no copy of a multi-GB resource in memory.
        func transfer(_ out: FileHandle?, buffer: inout [UInt8]) throws -> Data {
            guard let url else {
                let data = try read(0, length)
                try out?.write(contentsOf: data)
                return Data(SHA256.hash(data: data))
            }
            let f = try FileHandle(forReadingFrom: url)
            defer { try? f.close() }
            var hash = SHA256()
            try buffer.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                guard let base = raw.baseAddress, !raw.isEmpty else { throw bad }
                var pos = 0
                var nextCheck = 0
                while pos < length {
                    try Task.checkCancellation()
                    if pos >= nextCheck {
                        try checkMemory()
                        nextCheck = pos + 16 * 1024 * 1024
                    }
                    let n = Darwin.pread(f.fileDescriptor, base, min(raw.count, length - pos), off_t(start + pos))
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw Problem("Не удалось дочитать файл " + url.lastPathComponent) }
                    hash.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: n))
                    if let out {
                        var sent = 0
                        while sent < n {
                            let written = Darwin.write(out.fileDescriptor, base.advanced(by: sent), n - sent)
                            if written < 0 && errno == EINTR { continue }
                            guard written > 0 else {
                                throw Problem(errno == ENOSPC ? "Не хватает места для пакета NUP." : "Не удалось записать пакет NUP.")
                            }
                            sent += written
                        }
                    }
                    pos += n
                }
            }
            return Data(hash.finalize())
        }
    }
    struct Dir {
        let name: String
        var dirs = [String:Int]()
        var files = [String:Part]()
    }
    struct Tree {
        var dirs = [Dir(name:"base"),Dir(name:"exefs"),Dir(name:"romfs")]
        var count = 0
        var meta = Data()
        init() { dirs[0].dirs = ["exefs":1,"romfs":2] }
        mutating func add(_ path: [String], _ part: Part, to root: Int = 2) throws {
            guard let name = path.last, count < 200000,
                  path.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 &&
                      !$0.contains("/") && !$0.contains("\\") && !$0.contains("\0") }) else { throw bad }
            var i = root
            for c in path.dropLast() {
                guard dirs[i].files[c] == nil else { throw bad }
                if let j = dirs[i].dirs[c] { i = j }
                else {
                    let j = dirs.count
                    guard j < 100000 else { throw bad }
                    dirs[i].dirs[c] = j
                    dirs.append(Dir(name:c))
                    i = j
                }
            }
            guard dirs[i].files[name] == nil, dirs[i].dirs[name] == nil else {
                throw Problem("Два ресурса с одинаковым путём — " + path.joined(separator:"/"))
            }
            dirs[i].files[name] = part
            count += 1
        }
        mutating func metadata(_ type: Int, _ data: Data) {
            var h = Data(count:8)
            h.put(0,type,2); h.put(4,data.count)
            meta.append(h); meta.append(data)
        }
        mutating func rom(_ src: Part) throws {
            let h = try src.read(0,80)
            guard try h.number(0,8) == 80 else { throw bad }
            func table(_ off: Int) throws -> Data {
                let n = try h.number(off+8,8)
                guard n <= 32*1024*1024 else { throw bad }
                return try src.read(h.number(off,8),n)
            }
            let dirs = try table(24), files = try table(56), base = try h.number(72,8)
            let end = 0xffffffff
            var pending: [(Int,[String])] = [(0,[])]
            var seen = Set<Int>(), used = Set<Int>()
            func name(_ d: Data, _ p: Int) throws -> String {
                let n = try d.number(p)
                guard n <= 255, p+4+n <= d.count, let s = String(data:d.subdata(in:p+4..<p+4+n),encoding:.utf8) else { throw bad }
                return s
            }
            while let (i,path) = pending.popLast() {
                guard path.count < 64 else { throw bad }
                var child = try dirs.number(i+8)
                while child != end {
                    guard child != 0, seen.insert(child).inserted, seen.count < 100000 else { throw bad }
                    pending.append((child,try path + [name(dirs,child+20)]))
                    child = try dirs.number(child+4)
                }
                var f = try dirs.number(i+12)
                while f != end {
                    guard used.insert(f).inserted else { throw bad }
                    let offset = try files.number(f+8,8)
                    guard offset <= src.length-base else { throw bad }
                    try add(path + [name(files,f+28)],src.slice(base+offset,files.number(f+16,8)))
                    f = try files.number(f+4)
                }
            }
        }
        mutating func nro(_ src: Part, assets: Part? = nil) throws -> Int {
            let h = try src.read(0,128)
            guard h[16..<20] == Data("NRO0".utf8) else { throw bad }
            guard try h.number(28) & 2 == 0 else { throw bad }
            let n = try h.number(24)
            var pos = 0
            for i in [32,40,48] {
                let size = try h.number(i+4)
                guard try h.number(i) == pos, size % 4096 == 0 else { throw bad }
                pos += size
            }
            guard n == pos, n >= 4096, try h.number(36) >= 4096 else { throw bad }
            try add(["main"],src.slice(0,n),to:1)
            let digest = Data(SHA256.hash(data:try src.read(0,min(n,65536))))
            let id = 0x05f0000000000000 | (try digest.number(0,5) << 12)
            var npdm = Data(count:0x100)
            npdm.set(0,Data("META".utf8)); npdm[12] = 5
            npdm.put(112,128); npdm.put(116,128)
            npdm.set(128,Data("ACI0".utf8)); npdm.put(144,id,8)
            try add(["main.npdm"],Part(npdm),to:1)
            let a = try assets ?? src.slice(n,src.length-n)
            if a.length > 0 {
                let header = try a.read(0,56)
                guard header.prefix(4) == Data("ASET".utf8), try header.number(4) == 0 else { throw bad }
                for p in [8,24,40] {
                    let size = try header.number(p+8,8)
                    if size == 0 { continue }
                    let start = try header.number(p,8)
                    guard start >= 56 else { throw bad }
                    let section = try a.slice(start,size)
                    if p == 40 { try rom(section); continue }
                    guard size <= 8*1024*1024 else { throw bad }
                    var data = try section.read(0,size)
                    if p == 24 {
                        guard size == 0x4000 else { throw bad }
                        data.put(0x3078,id,8); data.put(0x3070,id+4096,8)
                    }
                    metadata(p == 8 ? 3 : 2,data)
                }
            }
            return id
        }
        func write(_ target: URL, id: Int, title: String) throws -> URL {
            try checkMemory()
            let fm = FileManager.default
            try fm.createDirectory(at:target,withIntermediateDirectories:true)
            let temp = target.appendingPathComponent(UUID().uuidString+".partial")
            guard fm.createFile(atPath:temp.path,contents:nil) else { throw bad }
            defer { try? fm.removeItem(at:temp) }
            let out = try FileHandle(forWritingTo:temp)
            defer { try? out.close() }
            var pool = Data(), slots = Data(), objects = [Part]()
            let fileBase = 112 + dirs.count*24
            var toc = Data(count:fileBase + count*80)
            toc.set(0,Data([84,79,67,1])); toc.put(4,1)
            toc.put(8,dirs.count,8); toc.put(16,count,8)
            toc.put(48,id,8); toc.put(60,1); toc.put(64,2)
            func record(_ p:Int, _ name:String) {
                toc.put(p,pool.count); toc.put(p+4,name.utf8.count)
                pool.append(contentsOf:name.utf8)
            }
            func slot(_ x:Int) {
                var s = Data(count:4); s.put(0,x); slots.append(s)
            }
            for (i,dir) in dirs.enumerated() {
                let p = 112+i*24
                record(p,dir.name)
                toc.put(p+8,slots.count/4); toc.put(p+12,dir.dirs.count+dir.files.count)
                for j in dir.dirs.values.sorted() { slot(j) }
                for name in dir.files.keys.sorted() {
                    record(fileBase+objects.count*80,name)
                    slot(dirs.count+objects.count)
                    objects.append(dir.files[name]!)
                }
            }
            toc.append(slots)
            toc.put(24,toc.count,8); toc.put(32,pool.count,8); toc.append(pool)
            let blob = (128+toc.count+15) & ~15
            try out.seek(toOffset:UInt64(blob))
            if !meta.isEmpty {
                toc.put(80,blob,8); toc.put(88,meta.count)
                try out.write(contentsOf:meta)
            }
            var buffer = [UInt8](repeating: 0, count: bufferSize)
            for (i,part) in objects.enumerated() {
                try autoreleasepool {
                    let p = fileBase+i*80
                    if part.length > 0 {
                        let offset = (Int(try out.offset())+15) & ~15
                        try out.seek(toOffset:UInt64(offset))
                        toc.put(p+8,part.length,8); toc.put(p+16,offset,8); toc.put(p+24,part.length,8)
                    }
                    toc.set(p+32,try part.transfer(out, buffer: &buffer))
                }
            }
            let digest = Data(SHA256.hash(data:toc))
            var header = Data(count:128)
            header.set(0,Data([78,85,80,1])); header.put(4,128,2); header.put(8,128,8)
            header.put(16,toc.count,8); header.set(24,digest); header.put(56,blob,8)
            header.put(64,Int(try out.offset()),8); header.put(72,1)
            header.set(80,Data(digest.prefix(16)))
            try out.seek(toOffset:0); try out.write(contentsOf:header); try out.write(contentsOf:toc)
            try out.close()
            let fingerprint = digest.prefix(8).map { String(format:"%02x",$0) }.joined()
            let dest = target.appendingPathComponent(title + String(format:" [%016llX] ",UInt64(id))+fingerprint+".nup")
            if fm.fileExists(atPath:dest.path) {
                let prior = try Part(dest)
                if prior.length == (try header.number(64,8)), try prior.read(0,128) == header { return dest }
                throw Problem("Файл порта повреждён. Перемести его из папки games и повтори импорт.")
            }
            try fm.moveItem(at:temp,to:dest)
            return dest
        }
    }

    struct Receipt: Equatable {
        let archive: URL
        let resourceCount: Int
        let resourceBytes: Int64
        var portID: String? = nil

        var summary: String {
            let size = ByteCountFormatter.string(fromByteCount: resourceBytes, countStyle: .file)
            return "Пакет готов — " + archive.lastPathComponent + "\nФайлов ресурсов: " + String(resourceCount) + " · " + size
        }
    }

    private enum Codec: UInt32 {
        case frame = 1, zstd, nrolz, yaz0
    }

    static func suffix(_ url: URL) -> String? {
        let name = url.lastPathComponent.lowercased()
        return [".nro", ".nrolz", ".snro", ".nro.szs", ".nro.zs", ".nro.zst"].first { name.hasSuffix($0) }
    }

    private static func hasNROHeader(_ url: URL) -> Bool {
        guard let part = try? Part(url), part.length >= 4096 else { return false }
        return (try? part.read(16, 4)) == Data("NRO0".utf8)
    }

    static func isPort(_ url: URL) -> Bool {
        if suffix(url) != nil { return true }
        guard !url.hasDirectoryPath,
              !["nup","nsp","nsz","xci","xcz"].contains(url.pathExtension.lowercased()) else { return false }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return hasNROHeader(url)
    }

    // Prefer explicit signatures over file extensions. Raw LZ4 has no magic.
    private static func wrapper(_ source: Part, url: URL) throws -> Codec? {
        let prefix = try source.read(0, min(20, source.length))
        if prefix.starts(with: "Yaz0".utf8) { return .yaz0 }
        if prefix.starts(with: [0x28, 0xb5, 0x2f, 0xfd]) { return .zstd }
        if prefix.count == 20 && prefix[16..<20] == Data("NRO0".utf8) { return nil }
        if suffix(url) == ".nrolz" { return .nrolz }
        throw Problem("Не удалось распознать NRO. Проверь формат и целостность файла.")
    }

    private static func unpack(_ part: Part, codec: Codec, into output: FileHandle, limit: Int) throws {
        let cap = (codec == .nrolz || codec == .yaz0 ? 128 : 512) * 1024 * 1024
        guard part.length <= cap, limit <= cap else {
            throw Problem("Сжатый модуль слишком велик. Открой распакованный NRO.")
        }
        guard let url = part.url else { throw bad }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        try input.seek(toOffset: UInt64(part.start))
        #if os(iOS)
        let status = forge_decode_port(codec.rawValue, input.fileDescriptor, output.fileDescriptor,
                                       UInt64(part.length), UInt64(limit))
        guard status == 0 else {
            throw Problem("Не удалось распаковать NRO. Проверь целостность файла и свободное место.")
        }
        #else
        throw Problem("Для распаковки требуется нативный декодер NXForgeGG.")
        #endif
    }

    // Decode wrappers first, then normalize an aligned, internally compressed
    // NRO. Keep the original ASET section file-backed, even for large RomFS.
    private static func loadPort(_ url: URL, workspace: URL, tree: inout Tree) throws -> Int {
        func temporary(_ name: String, write: (FileHandle) throws -> Void) throws -> Part {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            let path = workspace.appendingPathComponent(name)
            guard FileManager.default.createFile(atPath: path.path, contents: nil) else { throw bad }
            let output = try FileHandle(forWritingTo: path)
            do {
                try write(output)
                try output.close()
            } catch {
                try? output.close()
                throw error
            }
            return try Part(path)
        }

        var source = try Part(url)
        if let codec = try wrapper(source, url: url) {
            let wrapped = source
            source = try temporary("unwrapped.nro") { out in
                let limit = (codec == .zstd ? 512 : 128) * 1024 * 1024
                try unpack(wrapped, codec: codec, into: out, limit: limit)
            }
        }
        let head = try source.read(0, 128)
        guard head[16..<20] == Data("NRO0".utf8) else { throw bad }
        let flags = try head.number(28)
        if flags & 2 == 0 { return try tree.nro(source) }

        var page = try source.read(0, 4096)
        let stored = try page.number(24)
        let compressed = try page.number(0x90)
        let imageSize = try page.number(48) + page.number(52)
        guard flags & 1 == 1, try page.number(60) == 128,
              page[128..<132] == Data("NRA0".utf8),
              try page.number(0x98) == 32, try page.number(0x9c) == 0xe0,
              compressed > 4096, (compressed + 4095) & ~4095 == stored,
              stored <= source.length, imageSize > 4096, imageSize <= 512 * 1024 * 1024,
              imageSize % 4096 == 0 else { throw bad }
        let frame = try source.slice(4096, compressed - 4096)
        guard try frame.read(0, 4) == Data([4, 34, 77, 24]) else { throw bad }
        let expected = page.subdata(in: 0xe0..<0x100)
        page.put(24, imageSize)
        page.put(28, flags & ~2)
        page.put(60, 0)
        page.resetBytes(in: 128..<256)
        let image = try temporary("main.nro") { output in
            try output.write(contentsOf: page)
            try unpack(frame, codec: .frame, into: output, limit: imageSize - 4096)
        }
        guard image.length == imageSize else { throw bad }
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        let digest = try image.slice(4096, imageSize - 4096).transfer(nil, buffer: &buffer)
        guard digest == expected else {
            throw Problem("Контрольная сумма распакованного NRO не совпадает.")
        }
        let assets = try source.slice(stored, source.length - stored)
        return try tree.nro(image, assets: assets)
    }

    struct Selection: Error, Identifiable {
        let id = UUID()
        let folder: URL
        let paths: [String]
    }

    static let archives: Set<String> = ["nsp", "nsz", "xci", "nup"]
    private static let excluded: Set<String> = ["keys", "pem", "p12", "pfx", "mobileprovision", "ipa", "xcz"]

    // Hints from another device are compared to enumerated names only. Never
    // construct a local URL from a path supplied by a launcher.
    static func matches(_ paths: [String], hint: String?) -> [String] {
        guard var wanted = hint?.lowercased(), !wanted.isEmpty else { return [] }
        if wanted.hasPrefix("sdmc:") { wanted.removeFirst(5) }
        let components = wanted.split(separator: "/")
        guard let file = components.last, !components.contains(".."), !components.contains(".") else { return [] }
        let key = components.joined(separator: "/")
        let exact = paths.filter { $0.lowercased() == key || $0.lowercased().hasSuffix("/" + key) }
        if !exact.isEmpty { return exact }
        return paths.filter { $0.lowercased().split(separator: "/").last == file }
    }

    // A bounded summary of loose files. Keep no per-asset URL list between scans.
    struct Inventory {
        var count = 0
        var bytes: Int64 = 0
        var largest: String?
        var largestSize: Int64 = 0

        mutating func add(_ path: [String], length: Int) throws {
            let n = Int64(length)
            guard n >= 0, bytes <= Int64.max - n else { throw bad }
            count += 1
            bytes += n
            if largest == nil || n > largestSize {
                largest = path.joined(separator: "/")
                largestSize = n
            }
        }

        var summary: String {
            String(count) + " файлов · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
    }

    struct Index {
        typealias Item = (path: [String], url: URL)
        var mains = [Item]()
        var ports = [Item]()
        var images = [Item]()
        var candidates: [Item] { mains + ports + images }
        var paths: [String] { candidates.map { $0.path.joined(separator: "/") } }
        var hint: String?
        var loose = Inventory()
        var packedFile: String?
        var portPaths: [String] { ports.map { $0.path.joined(separator: "/") }.sorted() }

        func suggestedPorts(hint: String?, launcher: String?) -> [String] {
            let matches = ForgePort.matches(portPaths, hint: hint)
            if !matches.isEmpty { return matches }
            guard let launcher else { return [] }
            let parent = launcher.split(separator: "/").dropLast().map(String.init)
            guard !parent.isEmpty else { return [] }
            return ports.filter { $0.path.starts(with: parent) }.map { $0.path.joined(separator: "/") }.sorted()
        }
        var nestedImages: [URL] {
            images.filter { $0.path.count > 1 }.map { $0.url }.sorted { $0.path < $1.path }
        }
    }

    enum ResourceScope: String, CaseIterable {
        case package = "Папка игры"
        case tree = "Вся папка"
        case nearby = "Рядом с NRO"
        case matched = "Автоподбор"
    }

    static func isInsideGames(_ file: URL, target: URL) -> Bool {
        let base = target.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let path = file.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return !base.isEmpty && path.starts(with: base)
    }

    // Loose source folders share Documents/games with installed titles.
    // Only installed titles may get a library card with a directory delete action.
    static func isInstalledDirectory(_ dir: URL, hasBuild: @autoclosure () -> Bool = false) -> Bool {
        let fm = FileManager.default
        let name = dir.lastPathComponent
        guard (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              !fm.fileExists(atPath: dir.appendingPathComponent("switch").path) else { return false }
        if fm.fileExists(atPath: dir.appendingPathComponent("game.tsv").path) { return true }
        guard name.utf8.count == 16, name.allSatisfy({ $0.isHexDigit }) else { return false }
        return ["name.txt", "source.txt", "settings.tsv", "hyperflags.tsv", "rewrite-cache"].contains {
            fm.fileExists(atPath: dir.appendingPathComponent($0).path)
        } || hasBuild()
    }

    static func discover(_ url: URL, target: URL) throws -> Index {
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        return try index(url, target: target, search: true)
    }

    // Drain Foundation temporaries once per entry, even if a single folder
    // contains tens of thousands of assets. Only the current path is materialized.
    private static func walk(_ url: URL, target: URL, search: Bool,
                             visit: ([String], URL, Bool) throws -> Void) throws {
        try checkMemory()
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey, .isRegularFileKey]
        let targetPath = target.standardizedFileURL.path
        let local = url.standardizedFileURL.path == targetPath
        var failure: Error?
        guard let it = fm.enumerator(at: url, includingPropertiesForKeys: Array(keys),
                                     options: [], errorHandler: { _, error in
            failure = error
            return false
        }) else { throw Problem("Не удалось прочитать папку игры.") }
        var visited = 0
        while true {
            let more = try autoreleasepool { () throws -> Bool in
                guard var u = it.nextObject() as? URL else { return false }
                try Task.checkCancellation()
                visited += 1
                if visited % 256 == 0 { try checkMemory() }
                guard visited <= 200000 else { throw Problem("Больше 200 000 файлов и папок. Уточни область поиска.") }
                let info = try u.resourceValues(forKeys: keys)
                let name = u.lastPathComponent
                let lower = name.lowercased()
                let hidden = (info.isHidden == true || name.hasPrefix(".")) && lower != ".nrr"
                if info.isSymbolicLink == true || hidden {
                    if info.isDirectory == true { it.skipDescendants() }
                    return true
                }
                if info.isDirectory == true {
                    let protected = ["saves", "save", "save_device", "rewrite-cache", "snapshots"].contains(lower)
                    let gameFolder = (local && it.level == 1) || u.deletingLastPathComponent().standardizedFileURL.path == targetPath
                    let internalTitle = gameFolder && isInstalledDirectory(u)
                    if protected || internalTitle || (!search && u.standardizedFileURL.path == targetPath) {
                        it.skipDescendants()
                    }
                    return true
                }
                let ext = u.pathExtension.lowercased()
                guard info.isRegularFile == true, !excluded.contains(ext),
                      !["prod.keys", "title.keys", "console.keys", "keys.txt"].contains(lower) else { return true }
                let path = Array(u.pathComponents.suffix(it.level))
                guard !path.isEmpty else { throw bad }
                let internalFile = path.dropLast().contains { ["romfs", "exefs", ".nrr"].contains($0.lowercased()) }
                let image = !internalFile && archives.contains(ext)
                if image && !search { return true }
                u.removeAllCachedResourceValues()
                try visit(path, u, internalFile)
                return true
            }
            if !more { break }
        }
        if let failure { throw failure }
    }

    private static func index(_ url: URL, target: URL, search: Bool) throws -> Index {
        var result = Index()
        var hints = Set<String>()
        try walk(url, target: target, search: search) { path, u, internalFile in
            let name = u.lastPathComponent
            let ext = u.pathExtension.lowercased()
            let item: Index.Item = (path, u)
            if hints.count < 2, name.lowercased() == "nextnropath", let p = try? Part(u), p.length <= 4096,
               let bytes = try? p.read(0, p.length) {
                let value = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { hints.insert(value) }
            }
            if !internalFile && archives.contains(ext) {
                result.images.append(item)
            } else if name == "main" && path.dropLast().last?.lowercased() == "exefs" {
                result.mains.append(item)
            } else if !internalFile && (suffix(u) != nil ||
                        (["", "bin", "dat", "nro0", "elf"].contains(ext) && hasNROHeader(u))) {
                result.ports.append(item)
            } else if search && !["nextnropath", "nextargv"].contains(name.lowercased()) {
                if ["zip", "7z", "rar"].contains(ext) && result.packedFile == nil {
                    result.packedFile = path.joined(separator: "/")
                }
                if let length = try u.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    try result.loose.add(path, length: length)
                }
            }
        }
        if hints.count == 1 { result.hint = hints.first }
        return result
    }

    static func preview(_ url: URL, target: URL, selected: String, resources: ResourceScope) throws -> Inventory {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let found = try index(url, target: target, search: false)
        guard let item = found.ports.first(where: { $0.path.joined(separator: "/") == selected }) else {
            throw Problem("NRO больше не найден. Обнови список.")
        }
        var result = Inventory()
        try visitResources(url, target: target, found: found, entry: item.path, exe: item.url, scope: resources) { rel, part in
            try result.add(rel, length: part.length)
        }
        return result
    }

    // Preview and packaging must agree about roots, exclusions and RomFS paths.
    private static func visitResources(_ url: URL, target: URL, found: Index, entry: [String], exe: URL,
                                       scope: ResourceScope, visit: ([String], Part) throws -> Void) throws {
        let parent = Array(entry.dropLast())
        let ports = found.ports, mains = found.mains
        let root: [String]
        switch scope {
        case .tree: root = []
        case .package:
            // A downloaded game often wraps an SD root: Game/switch/Port/file.nro
            // plus Game/data. Preserve switch/ and its siblings, not Game/.
            if let sd = parent.firstIndex(where: { $0.lowercased() == "switch" }) {
                root = Array(parent.prefix(sd))
            } else if mains.count + ports.count == 1 {
                // A single unwrapped port can have bin/demo.nro and data/ side by side.
                root = []
            } else {
                root = Array(parent.prefix(1))
            }
        case .nearby, .matched: root = parent
        }
        let stem = (suffix(exe).map { String(exe.lastPathComponent.dropLast($0.count)) }
            ?? exe.deletingPathExtension().lastPathComponent).lowercased()
        // Preserve loose resources and embedded RomFS modules, exclude other
        // entry points and subtrees belonging to nested games.
        let entries = Set(ports.map { $0.path })
        let hasSiblingExeFS = mains.contains { $0.0.dropLast(2).elementsEqual(root) }
        var otherRoots = Set<[String]>()
        for (index, other) in (mains + ports).enumerated() where other.path != entry {
            let dir = Array(other.0.dropLast(index < mains.count ? 2 : 1))
            if scope == .package, let sd = dir.firstIndex(where: { $0.lowercased() == "switch" }) {
                let bundle = Array(dir.prefix(sd))
                if bundle.count > root.count && bundle.starts(with: root) && !parent.starts(with: bundle) {
                    otherRoots.insert(bundle)
                }
            }
            if dir.count > root.count && dir.starts(with: root) && !parent.starts(with: dir) {
                otherRoots.insert(dir)
            }
        }
        try walk(url, target: target, search: false) { path, u, _ in
            guard !entries.contains(path), path.starts(with: root) else { return }
            if !otherRoots.isEmpty && (root.count..<path.count).contains(where: {
                otherRoots.contains(Array(path.prefix($0)))
            }) { return }
            var rel = Array(path.dropFirst(root.count))
            if scope == .matched, let first = rel.first?.lowercased() {
                let dirs = ["romfs", ".nrr", "assets", "data", "resources", "res", "gamedata", stem]
                let loose = ["pak", "obb", "wad", "pck", "rpa", "vpk", "bundle"]
                let named = first.hasPrefix(stem + ".")
                let known = ["data.bin", "data.dat", "resource.bin", "game.bin", "game.dat"]
                if rel.count > 1 {
                    if !dirs.contains(first) { return }
                } else if !named && !known.contains(first) && !loose.contains(u.pathExtension.lowercased()) {
                    return
                }
            }
            if hasSiblingExeFS && rel.first?.lowercased() == "exefs" { return }
            if scope == .tree || scope == .package {
                // Keep SD paths relative to games. A RomFS on the
                // executable's ancestor chain is a mount, not a prefix.
                if ["nextnropath", "nextargv"].contains(u.lastPathComponent.lowercased()) { return }
                if let i = rel.dropLast().firstIndex(where: { $0.lowercased() == "romfs" }),
                   parent.dropFirst(root.count).starts(with: rel.prefix(i)) {
                    rel.removeFirst(i + 1)
                }
            } else if rel.first?.lowercased() == "romfs" { rel.removeFirst() }
            try visit(rel, Part(u))
        }
    }

    static func prepare(_ url: URL, target: URL, selected: String? = nil,
                        search: Bool = false, resources: ResourceScope? = nil) throws -> Receipt? {
        let fm = FileManager.default
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        let folder = try url.resourceValues(forKeys:[.isDirectoryKey]).isDirectory == true
        if !folder, isInsideGames(url, target: target), isPort(url) {
            // Selecting a single file already inside games grants the same
            // local resource tree as the dashboard's discovery results.
            let base = target.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            let file = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            guard file.count > base.count, file.starts(with: base) else { throw bad }
            return try prepare(target, target: target, selected: file.dropFirst(base.count).joined(separator: "/"),
                               search: true, resources: resources ?? .package)
        }
        let workspace = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: workspace) }
        var name = url.lastPathComponent
        var tree = Tree()
        var id: Int
        if !folder {
            if let ext = suffix(url) {
                name = String(name.dropLast(ext.count))
            } else {
                guard hasNROHeader(url) else { return nil }
                name = url.deletingPathExtension().lastPathComponent
            }
            id = try loadPort(url, workspace: workspace, tree: &tree)
            // A single NRO picked in Files must not lose adjacent assets.
            // Restrict to conventional resource names so unrelated games in
            // the same directory are not silently added to this package.
            let parent = url.deletingLastPathComponent()
            // Some Files providers grant access to the selected file only.
            // Keep importing the executable when sibling enumeration is denied.
            if let found = try? index(parent, target: target, search: false),
               let entry = found.ports.first(where: {
                $0.url.standardizedFileURL == url.standardizedFileURL
            }) {
                try visitResources(parent, target: target, found: found,
                                   entry: entry.path, exe: url,
                                   scope: resources ?? .matched) { rel, part in
                    try tree.add(rel, part)
                }
            }
        } else {
            let found = try index(url, target: target, search: search)
            let mains = found.mains, ports = found.ports
            let candidates = found.candidates
            if candidates.isEmpty && selected == nil { return nil }
            let paths = found.paths
            let choice: Int
            if let selected {
                guard let index = paths.firstIndex(of: selected) else {
                    throw Problem("Выбранный файл больше не найден. Открой папку заново.")
                }
                choice = index
            } else if paths.count == 1 {
                choice = 0
            } else {
                throw Selection(folder: url, paths: paths.sorted())
            }
            let candidate = candidates[choice]
            if choice >= mains.count + ports.count {
                let src = candidate.url
                if url == target || isInsideGames(src, target: target) {
                    return Receipt(archive: src, resourceCount: 0, resourceBytes: 0)
                }
                let dest = target.appendingPathComponent(src.lastPathComponent)
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                if src.standardizedFileURL.path != dest.standardizedFileURL.path {
                    guard !fm.fileExists(atPath: dest.path) else {
                        throw Problem("В games уже есть файл с таким именем. Переименуй один из файлов.")
                    }
                    let staging = target.appendingPathComponent("." + UUID().uuidString + ".partial")
                    defer { try? fm.removeItem(at: staging) }
                    try fm.copyItem(at: src, to: staging)
                    try Task.checkCancellation()
                    try fm.moveItem(at: staging, to: dest)
                }
                return Receipt(archive: dest, resourceCount: 0, resourceBytes: 0)
            } else if choice < mains.count {
                let main = candidate
                if paths.count > 1, main.0.count > 2 { name = main.0[main.0.count - 3] }
                let root = Array(main.0.dropLast(2))
                let npdm = main.url.deletingLastPathComponent().appendingPathComponent("main.npdm")
                guard let part = try? Part(npdm) else {
                    throw Problem("В ExeFS отсутствует main.npdm.")
                }
                let h = try part.read(0,128)
                guard h.prefix(4) == Data("META".utf8), try Part(main.1).read(0,4) == Data("NSO0".utf8) else { throw bad }
                let aci = try part.read(h.number(112),24)
                guard aci.prefix(4) == Data("ACI0".utf8) else { throw bad }
                id = try aci.number(16,8)
                try walk(url, target: target, search: false) { path, u, _ in
                    guard path.starts(with: root) else { return }
                    let rel = Array(path.dropFirst(root.count))
                    switch rel.first?.lowercased() {
                    case "exefs": try tree.add(Array(rel.dropFirst()),Part(u),to:1)
                    case "romfs": try tree.add(Array(rel.dropFirst()),Part(u))
                    case "control.nacp","icon.jpg":
                        let p = try Part(u)
                        guard p.length <= 8*1024*1024 else { throw bad }
                        tree.metadata(rel.first?.lowercased() == "icon.jpg" ? 3 : 2,try p.read(0,p.length))
                    default: break
                    }
                }
            } else {
                let (entry, exe) = candidate
                if paths.count > 1 || search || url.standardizedFileURL.path == target.standardizedFileURL.path {
                    name = suffix(exe).map { String(exe.lastPathComponent.dropLast($0.count)) }
                        ?? exe.deletingPathExtension().lastPathComponent
                }
                id = try loadPort(exe, workspace: workspace, tree: &tree)
                let scope = resources ?? ((url == target || isInsideGames(url, target: target)) ? .package : (search ? .matched : .nearby))
                try visitResources(url, target: target, found: found, entry: entry, exe: exe, scope: scope) { rel, part in
                    try tree.add(rel, part)
                }
            }
        }
        let title = String(name.filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" }.prefix(36))
        let archive = try tree.write(target,id:id,title:title.isEmpty ? "Игра" : title)
        var pending = [2] // RomFS root
        var count = 0
        var bytes: Int64 = 0
        while let index = pending.popLast() {
            let dir = tree.dirs[index]
            pending.append(contentsOf: dir.dirs.values)
            count += dir.files.count
            for part in dir.files.values { bytes += Int64(part.length) }
        }
        return Receipt(archive:archive,resourceCount:count,resourceBytes:bytes, portID: String(format: "%016llX", UInt64(id)))
    }
}
