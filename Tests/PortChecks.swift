import Foundation
import CryptoKit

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
        word(24,4096)
        try d.write(to:exe)
        do { _ = try ForgePort.prepare(exe,target:out); fatalError("invalid size") }
        catch is ForgePort.Problem {}
        let other = try ForgePort.prepare(input.appendingPathComponent("resource.bin"),target:out)
        precondition(other == nil)
        print("Port import checks passed")
    }
}
