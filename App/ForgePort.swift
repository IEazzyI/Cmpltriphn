import Foundation
import CryptoKit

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
            self.url = url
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
            guard let url else { return bytes.subdata(in: s.start..<(s.start+n)) }
            let f = try FileHandle(forReadingFrom: url)
            defer { try? f.close() }
            try f.seek(toOffset: UInt64(s.start))
            guard let d = try f.read(upToCount: n), d.count == n else { throw bad }
            return d
        }
        func transfer(_ out: FileHandle) throws -> Data {
            let f = try url.map { try FileHandle(forReadingFrom: $0) }
            defer { try? f?.close() }
            try f?.seek(toOffset: UInt64(start))
            var hash = SHA256()
            var left = length
            while left > 0 {
                try Task.checkCancellation()
                let n = min(left, 1024*1024)
                let block = try f?.read(upToCount: n) ?? read(length-left,n)
                guard block.count == n else { throw bad }
                hash.update(data: block)
                try out.write(contentsOf: block)
                left -= n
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
            guard let name = path.last, path.count <= 64, count < 200000,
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
        mutating func nro(_ src: Part) throws -> Int {
            let h = try src.read(0,128)
            guard h[16..<20] == Data("NRO0".utf8) else { throw bad }
            guard try h.number(28) & 2 == 0 else { throw Problem("Сжатый NRO пока не поддерживается.") }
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
            if src.length > n {
                let a = try src.slice(n,src.length-n)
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
            for (i,part) in objects.enumerated() {
                let p = fileBase+i*80
                if part.length > 0 {
                    let offset = (Int(try out.offset())+15) & ~15
                    try out.seek(toOffset:UInt64(offset))
                    toc.put(p+8,part.length,8); toc.put(p+16,offset,8); toc.put(p+24,part.length,8)
                }
                toc.set(p+32,try part.transfer(out))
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

        var summary: String {
            let size = ByteCountFormatter.string(fromByteCount: resourceBytes, countStyle: .file)
            return "Пакет готов — " + archive.lastPathComponent + "\nФайлов ресурсов: " + String(resourceCount) + " · " + size
        }
    }

    static func prepare(_ url:URL, target:URL) throws -> Receipt? {
        let fm = FileManager.default
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        let folder = try url.resourceValues(forKeys:[.isDirectoryKey]).isDirectory == true
        var tree = Tree()
        var id: Int
        if !folder {
            guard url.pathExtension.lowercased() == "nro" else { return nil }
            id = try tree.nro(Part(url))
        } else {
            var files = [([String],URL)]()
            func walk(_ root:URL, _ path:[String]) throws {
                guard path.count < 64 else { throw bad }
                for u in try fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil,options:.skipsHiddenFiles) {
                    let info = try u.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
                    guard info.isSymbolicLink != true, files.count < 200000 else { throw bad }
                    let next = path + [u.lastPathComponent]
                    if info.isDirectory == true { try walk(u,next) }
                    else { files.append((next,u)) }
                }
            }
            try walk(url,[])
            let mains = files.filter { $0.0.last == "main" && $0.0.dropLast().last?.lowercased() == "exefs" }
            let ports = files.filter { $0.1.pathExtension.lowercased() == "nro" }
            if mains.isEmpty && ports.isEmpty { return nil }
            guard mains.count == 1 || (mains.isEmpty && ports.count == 1) else {
                throw Problem("Найдено несколько игр. Выбери папку одной игры.")
            }
            if let main = mains.first {
                let root = Array(main.0.dropLast(2))
                guard let npdm = files.first(where: { $0.0 == Array(main.0.dropLast())+["main.npdm"] }) else {
                    throw Problem("В ExeFS отсутствует main.npdm.")
                }
                let part = try Part(npdm.1)
                let h = try part.read(0,128)
                guard h.prefix(4) == Data("META".utf8), try Part(main.1).read(0,4) == Data("NSO0".utf8) else { throw bad }
                let aci = try part.read(h.number(112),24)
                guard aci.prefix(4) == Data("ACI0".utf8) else { throw bad }
                id = try aci.number(16,8)
                for (path,u) in files where path.starts(with:root) {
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
                let (entry,exe) = ports[0]
                id = try tree.nro(Part(exe))
                let root = Array(entry.dropLast())
                for (path,u) in files where u != exe && path.starts(with:root) {
                    var rel = Array(path.dropFirst(root.count))
                    if rel.first?.lowercased() == "romfs" { rel.removeFirst() }
                    try tree.add(rel,Part(u))
                }
            }
        }
        let name = folder ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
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
        return Receipt(archive:archive,resourceCount:count,resourceBytes:bytes)
    }
}
