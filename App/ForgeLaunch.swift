import SwiftUI
import os

extension ForgeLaunchMode {
    static let settingKey = "forge_launch"

    static func saved(for id: String) -> Self {
        if let raw = GameSettingsFile.value(id, settingKey), let choice = Self(rawValue: raw) {
            return choice
        }
        return DeviceCompat.report.model.hasPrefix("iPhone") ? .automatic : .manual
    }
}

struct ForgeLaunchPlan {
    let tier: ForgeLaunchTier
    let recovery: ForgeLaunchRecovery?

    @MainActor static func make(for gameID: String?) async -> Self? {
        guard let id = gameID, !id.isEmpty, DeviceCompat.canRun,
              FlagDoctor.shared.session == nil else { return nil }
        switch ForgeLaunchMode.saved(for: id) {
        case .manual:
            return nil
        case .minimum:
            return Self(tier: .minimum, recovery: nil)
        case .automatic:
            let documents = Engine.documents
            let bundle = Bundle.main.bundleURL
            let fit = await Task.detached(priority: .userInitiated) {
                MemoryFitView.load(titleID: id, documents: documents, bundle: bundle)
            }.value
            let device = DeviceCompat.report
            let history = ForgeLaunchHistory(id)
            let minimumTier: ForgeLaunchTier
            switch fit.level {
            case .nofit: minimumTier = .minimum
            case .tight: minimumTier = .light
            default: minimumTier = .balanced
            }
            let tier = ForgeLaunchTier.choose(
                physical: device.memoryBytes,
                available: UInt64(clamping: os_proc_available_memory()),
                nativeBC: device.bcTextures == true,
                hot: ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue,
                switch2: GameSettingsFile.supportsSwitch2(id),
                floor: history.floor, required: minimumTier
            )
            return Self(tier: tier, recovery: ForgeLaunchRecovery(history: history, tier: tier))
        }
    }
}

struct ForgeLaunchSelector: View {
    let gameID: String
    @State private var mode: ForgeLaunchMode
    @State private var floor: ForgeLaunchTier
    @State private var writeFailed = false

    init(gameID: String) {
        self.gameID = gameID
        _mode = State(initialValue: ForgeLaunchMode.saved(for: gameID))
        _floor = State(initialValue: ForgeLaunchHistory(gameID).floor)
    }

    private var detail: String {
        switch mode {
        case .automatic:
            return "Учитываются требования игры, доступная память, графика и нагрев. После сбоя до первого кадра следующий запуск получит более лёгкие настройки, если это возможно."
        case .minimum:
            return "Портативный режим, экономия памяти, без генерации кадров. Масштаб 33 % в играх с поддержкой изменения разрешения."
        case .manual:
            return "Используются выбранный профиль и твои настройки игры."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Приоритет запуска").font(.headline)
            Picker("Приоритет запуска", selection: Binding(
                get: { mode },
                set: { choice in
                    guard GameSettingsFile.set(gameID, ForgeLaunchMode.settingKey, choice.rawValue) else {
                        writeFailed = true
                        return
                    }
                    mode = choice
                }
            )) {
                Text("Авто").tag(ForgeLaunchMode.automatic)
                Text("Минимум").tag(ForgeLaunchMode.minimum)
                Text("Вручную").tag(ForgeLaunchMode.manual)
            }
            .pickerStyle(.segmented)
            Text(detail).font(.footnote).foregroundStyle(.secondary)
            if mode != .manual {
                Text("Чтобы применить свои настройки графики и FPS, выбери «Вручную».")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if mode == .automatic && floor != .balanced {
                Button("Сбросить подбор после сбоя") {
                    ForgeLaunchHistory(gameID).reset()
                    floor = .balanced
                }
                .buttonStyle(.borderless)
            }
        }
        .onAppear {
            mode = ForgeLaunchMode.saved(for: gameID)
            floor = ForgeLaunchHistory(gameID).floor
        }
        .alert("Не удалось сохранить режим запуска", isPresented: $writeFailed) {
            Button("Закрыть") {}
        }
    }
}
