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
precondition(ForgeRules.ImageMode("descriptor1") == .reference)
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
