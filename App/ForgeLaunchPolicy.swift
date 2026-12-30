import Foundation

enum ForgeLaunchMode: String {
    case automatic, minimum, manual
}

enum ForgeTextures {
    static let key = "forge_textures"

    // Compatibility is expensive. Never opt in because of a mode change or a missing row.
    static func enabled(_ choice: String?) -> Bool { choice == "1" }

    // Wait for missing pipelines and retain render attachments across passes.
    // Preserve a one-level mip reduction on memory-constrained devices.
    static func overrides(tier: ForgeLaunchTier?, compatible: Bool) -> [String: String] {
        var result = tier?.switches ?? [:]
        if compatible {
            for key in ["DM_PSO_NOWAIT", "DM_PSO_NOWAIT_MS", "DM_NVN_MEMLESS", "DM_NVN_MS_FUSE",
                        "DM_NVN_POOL_SKIP_RETIRED", "DM_TEX_LOSSY", "DM_TEX_ADAPTIVE", "DM_BC6H_RGB9E5"] {
                result[key] = "0"
            }
            result["DM_NVN_BARRIER"] = "full"
            result["DM_NVN_TEX_MIP_SKIP"] = tier == .minimum ? "1" : "0"
        }
        return result
    }
}

enum ForgeLaunchTier: Int {
    case balanced, light, minimum

    var lighter: Self {
        switch self {
        case .balanced: return .light
        case .light, .minimum: return .minimum
        }
    }

    var scale: String {
        switch self {
        case .balanced: return "0.67"
        case .light: return "0.5"
        case .minimum: return "0.33"
        }
    }

    static func choose(physical: UInt64, available: UInt64, nativeBC: Bool, hot: Bool,
                       switch2: Bool, floor: Self, required: Self = .balanced) -> Self {
        if floor == .minimum || required == .minimum || physical < 5_000_000_000 || hot ||
            (available > 0 && available < 2_000_000_000) {
            return .minimum
        }
        if floor == .light || required == .light || physical < 7_000_000_000 || !nativeBC || switch2 ||
            (available > 0 && available < 4_000_000_000) {
            return .light
        }
        return .balanced
    }

    // A normal boot keeps the same profile, Metal warmup and texture quality as 0.10.
    // A constrained boot saves render memory without forcing synchronous pipeline work,
    // fewer command allocators, or experimental render-pass fusion.
    var switches: [String: String] {
        guard self != .balanced else { return [:] }
        var result = [
            "DM_OPMODE": "0", "DM_FPS_TARGET": "30", "DM_FRAMEGEN": "0",
            "DM_THERMAL_CAP": "1", "DM_RENDER_SCALE": scale,
            "DM_NVN_TEX_MIP_SKIP": self == .minimum ? "2" : "1",
            "DM_UE_TEXTURE_POOL": "512", "DM_BC6H_RGB9E5": "1"
        ]
        if self == .minimum {
            result["DM_PRESENT_UPSCALE"] = "off"
            result["DM_HDR"] = "0"
        }
        return result
    }

    // Use the host's low prewarm preset only if neither the game nor the
    // player has picked a warmup mode. Explicit archive preparation wins.
    func warmup(existing: Set<String>) -> [String: String] {
        guard self != .balanced, !existing.contains("DM_PSO_PREPARE_TAIL"),
              !existing.contains("DM_PSO_PREPARE_PERCENT") else { return [:] }
        return ["DM_PSO_PREPARE_TAIL": "1", "DM_PSO_TAIL_THREADS": "1",
                "DM_PSO_TAIL_QOS": "background", "DM_PSO_SEEN_FIRST": "1"]
            .filter { !existing.contains($0.key) }
    }
}

// A pending attempt survives an OS kill. Restore the prior floor once the
// renderer starts so temporary pressure never permanently lowers quality.
struct ForgeLaunchHistory {
    private let defaults: UserDefaults
    private let key: String

    init(_ id: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        key = "forge.launch.v1." + id.uppercased()
    }

    var floor: ForgeLaunchTier {
        ForgeLaunchTier(rawValue: defaults.integer(forKey: key)) ?? .balanced
    }

    fileprivate func save(_ tier: ForgeLaunchTier) {
        defaults.set(tier.rawValue, forKey: key)
    }

    func reset() { defaults.removeObject(forKey: key) }
}

struct ForgeLaunchRecovery {
    private let history: ForgeLaunchHistory
    private let tier: ForgeLaunchTier
    private let prior: ForgeLaunchTier

    init(history: ForgeLaunchHistory, tier: ForgeLaunchTier) {
        self.history = history
        self.tier = tier
        prior = history.floor
    }

    func start() {
        history.save(tier.lighter)
    }

    func finish(failedBeforeFrame: Bool) {
        if !failedBeforeFrame { history.save(prior) }
    }
}
