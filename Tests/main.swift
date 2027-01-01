import Foundation

let complete = ["title_id": "0123ABCD", "romfs": "full", "shaders": "present"]
func audit(_ fields: [String: String]) -> ForgeRules.Receipt {
    ForgeRules.inspect(complete.merging(fields, uniquingKeysWith: { _, next in next }), expected: "0123abcd")
}

precondition(audit([:]) == .complete)
precondition(audit(["title_id":"FFFF"]) == .mismatch)
precondition(audit(["shaders":"absent"]) == .missingShaders)
for kind in ["reference","absent",""] { precondition(audit(["romfs":kind]) == .externalData) }
for key in ["aoc_sparse","containers"] { precondition(audit([key:"file"]) == .externalData) }
precondition(ForgeRules.inspect(nil, expected:"") == .unreadable)
precondition(ForgeRules.ImageMode("full") == .stored)
precondition(ForgeRules.ImageMode("descriptor2") == .materialize)
precondition(ForgeRules.ImageMode("descriptor1") == .nup)
precondition(ForgeRules.ImageMode("future") == .unknown)
precondition(ForgeRules.fraction(.nan) == 0 && ForgeRules.fraction(1.1) == 1 && ForgeRules.fraction(-1) == 0)
precondition(!ForgeRules.enoughSpace(free: .max, needed: .max))
precondition(!ForgeRules.enoughSpace(free: 64<<20, needed: 1))
precondition(ForgeRules.enoughSpace(free: (64<<20) + 1, needed: 1))
precondition(!ForgeRules.enoughSpace(free: .max, needed: 0))
let sample = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: sample) }
for size in [0,1,15,16,17,4096] {
    let bytes = Data(repeating: 65, count: size)
    try bytes.write(to: sample)
    let result = try? ForgeRules.boundedRead(sample, limit: 16)
    precondition(result == ((1...16).contains(size) ? bytes : nil))
}
print("NXForgeGG rules passed: archive receipts, image modes, progress, disk and input bounds")

for a in 11...19 {
    for b in 11...19 {
        for x in [16,17,18,26,27] {
            for y in [16,17,18,26,27] {
                let range = ForgeRange(a,b,x,y)
                precondition(range.summary == ForgeRange(b,a,y,x).summary)
                precondition(range.supported == (a >= 14 && b >= 14 && x >= 26 && y >= 26))
            }
        }
    }
}
precondition(ForgeRange(11,11,16,16).summary == "A11 · iOS 16")
print("Target range checks passed")
precondition(ClassicTarget.resolve(ForgeRange(13,11,17,16)) == .ios16)
precondition(ClassicTarget.resolve(ForgeRange(11,12,17,17)) == nil)
precondition(ClassicTarget.resolve(ForgeRange(12,13,18,17)) == .ios17)
precondition(ClassicTarget.resolve(ForgeRange(12,13,26,18)) == nil)
precondition(ClassicTarget.resolve(ForgeRange(13,13,16,16)) == .ios16)
precondition(ClassicTarget.resolve(ForgeRange(13,13,26,17)) == .ios17)
precondition(!ForgeRange(13,13,26,26).supported)
precondition(ClassicTarget.ios16.folder != ClassicTarget.ios17.folder)

// Verify the split receipt against the actual companion. A reference or a
// truncated file must never appear as a successful self-contained export.
let splitManifest = ["title_id":"0123ABCD", "romfs":"absent", "romfs_omitted_bytes":"56", "shaders":"present"]
func splitAudit(_ fields: [String:String] = [:]) -> ForgeRules.Receipt {
    ForgeRules.inspect(splitManifest.merging(fields) { _, new in new }, expected: "0123abcd",
                       separate: true, image: sample)
}
var image = Data("DMROMFS1".utf8)
for value in [UInt64(32), 24, 1] {
    withUnsafeBytes(of: value.littleEndian) { image.append(contentsOf: $0) }
}
image.append(Data(count: 24))
try image.write(to: sample)
precondition(splitAudit() == .separate)
precondition(splitAudit(["shaders":"none"]) == .missingShaders)
precondition(splitAudit(["title_id":"1234"]) == .mismatch)
precondition(splitAudit(["containers":"ext.nup"]) == .externalData)
precondition(splitAudit(["romfs":"full"]) == .invalidCompanion)
precondition(splitAudit(["romfs_omitted_bytes":"55"]) == .invalidCompanion)
precondition(ForgeRules.inspect(splitManifest, expected:"0123abcd", separate:true) == .invalidCompanion)
for index in [7, 8, 16, 24] {
    var damaged = image
    damaged[index] = index == 7 ? 50 : 255
    try damaged.write(to: sample)
    precondition(splitAudit() == .invalidCompanion)
}
try Data(image.dropLast()).write(to: sample)
precondition(splitAudit() == .invalidCompanion)
try FileManager.default.removeItem(at: sample)
precondition(splitAudit() == .invalidCompanion)
print("Split IPA manifest and RomFS.img checks passed")

#if FORGE_EXPORT_PLAN
for kind in ["descriptor1", "descriptor2", "full"] {
    var plan = ExportPlanInfo(parsing: "romfs_kind=\(kind)\nromfs_image_len=400\nromfs=40\ntotal=240\nneeded=340")
    precondition(plan.canOmitRomfs)
    if kind == "full" {
        precondition(plan.totals(embedding: true) == (240, 340))
        precondition(plan.totals(embedding: false, withoutRomfs: true) == (200, 300))
    } else {
        precondition(plan.totals(embedding: true) == (600, 1100))
        precondition(plan.totals(embedding: false, withoutRomfs: true) == (200, 700))
        precondition(plan.totals(embedding: false) == (240, 340))
        plan.warnings = ["le jeu n'est pas dans l'IPA : placez game.nup", "keep"]
        precondition(plan.imageWarnings == ["keep"])
    }
}
print("NUP, NSP/XCI and full image export plans passed")
#endif
