import Foundation

@main
struct LaunchChecks {
    static func main() {
        func tier(_ ram: UInt64, available: UInt64 = 5_000_000_000, bc: Bool = true,
                  hot: Bool = false, switch2: Bool = false, floor: ForgeLaunchTier = .balanced,
                  required: ForgeLaunchTier = .balanced) -> ForgeLaunchTier {
            ForgeLaunchTier.choose(physical: ram * 1_000_000_000, available: available,
                                   nativeBC: bc, hot: hot, switch2: switch2, floor: floor, required: required)
        }

        precondition(tier(4, bc: false) == .minimum)
        precondition(tier(6, bc: false) == .light)
        precondition(tier(8) == .balanced)
        precondition(tier(8, bc: false) == .light)
        precondition(tier(8, switch2: true) == .light)
        precondition(tier(8, available: 3_000_000_000) == .light)
        precondition(tier(8, available: 1_500_000_000) == .minimum)
        precondition(tier(8, hot: true) == .minimum)
        precondition(tier(8, floor: .light) == .light)
        precondition(tier(8, floor: .minimum) == .minimum)
        precondition(tier(8, required: .minimum) == .minimum)
        precondition(tier(8, required: .light) == .light)
        precondition(tier(8, floor: .minimum, required: .light) == .minimum)
        for level in [ForgeLaunchTier.balanced, .light, .minimum] {
            let settings = level.switches
            precondition(settings["DM_FRAMEGEN"] == "0" && settings["DM_FPS_TARGET"] == "30")
            precondition(settings["DM_OPMODE"] == "0" && settings["DM_RENDER_SCALE"] == level.scale)
            precondition(settings["DM_NETWORK"] == nil && settings["DM_LANG"] == nil)
        }
        let minimum = ForgeLaunchTier.minimum.switches
        precondition(minimum["DM_LOW_MEMORY"] == "1" && minimum["DM_PSO_PREPARE_TAIL"] == "0")
        precondition(minimum["DM_RENDER_SCALE"] == "0.33")

        let suite = "launch-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let game = ForgeLaunchHistory("01ab", defaults: defaults)
        let other = ForgeLaunchHistory("01cd", defaults: defaults)
        let hot = ForgeLaunchRecovery(history: game, tier: .minimum)
        hot.start()
        hot.finish(failedBeforeFrame: false)
        precondition(game.floor == .balanced)

        // Simulate termination before the boot callback and a new app session.
        ForgeLaunchRecovery(history: game, tier: .balanced).start()
        let reopened = ForgeLaunchHistory("01AB", defaults: defaults)
        precondition(reopened.floor == .light && other.floor == .balanced)
        let retry = ForgeLaunchRecovery(history: reopened, tier: .light)
        retry.start()
        retry.finish(failedBeforeFrame: false)
        precondition(game.floor == .light)
        let failure = ForgeLaunchRecovery(history: game, tier: .light)
        failure.start()
        failure.finish(failedBeforeFrame: true)
        precondition(game.floor == .minimum)
        ForgeLaunchRecovery(history: game, tier: .minimum).start()
        precondition(game.floor == .minimum)
        game.reset()
        precondition(game.floor == .balanced)
        print("Launch policy and recovery checks passed")
    }
}
