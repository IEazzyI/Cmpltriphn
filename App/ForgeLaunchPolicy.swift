import Foundation

enum ForgeLaunchMode: String {
    case automatic, minimum, manual
}

enum ForgeTextures {
    static let key = "forge_textures"

    static func enabled(_ choice: String?, mode: ForgeLaunchMode) -> Bool {
        if let choice, choice == "1" || choice == "0" { return choice == "1" }
        return mode != .manual
    }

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

    // Handheld output avoids docked render targets even without a scale hook.
    var switches: [String: String] {
        var result = [
            "DM_OPMODE": "0", "DM_FPS_TARGET": "30", "DM_FRAMEGEN": "0",
            "DM_THERMAL_CAP": "1", "DM_RENDER_SCALE": scale,
            "DM_PSO_PREBUILD": "0", "DM_PSO_TAIL_THREADS": "1",
            "DM_PSO_TAIL_QOS": "background", "DM_PSO_SEEN_FIRST": "1",
            "DM_PSO_PREPARE_PERCENT": self == .balanced ? "8" : "5",
            "DM_PSO_WARM_MAX": self == .balanced ? "6000" : "3000"
        ]
        if self != .balanced {
            result["DM_LOW_MEMORY"] = "1"
            result["DM_NVN_TEX_MIP_SKIP"] = self == .minimum ? "2" : "1"
            result["DM_UE_TEXTURE_POOL"] = "512"
            result["DM_BC6H_RGB9E5"] = "1"
        }
        if self == .minimum {
            result["DM_NVN_MEMLESS"] = "1"
            result["DM_NVN_MS_FUSE"] = "1"
            result["DM_PSO_PREPARE_TAIL"] = "0"
            result["DM_PRESENT_UPSCALE"] = "off"
            result["DM_HDR"] = "0"
        }
        return result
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
