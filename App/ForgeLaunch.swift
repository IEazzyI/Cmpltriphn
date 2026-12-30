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
    let tier: ForgeLaunchTier?
    let compatible: Bool
    var switches: [String: String] { ForgeTextures.overrides(tier: tier, compatible: compatible) }
    var summary: String {
        let base: String
        switch tier {
        case nil: base = "Вручную"
        case .balanced: base = "Авто · графика из профиля игры"
        case .some(let level): base = "Приоритет запуска · масштаб " + level.scale + " · предел 30 FPS"
        }
        return base + (compatible ? " · совместимость текстур" : "")
    }
    let recovery: ForgeLaunchRecovery?

    @MainActor static func make(for gameID: String?) async -> Self? {
        guard let id = gameID, !id.isEmpty, DeviceCompat.canRun,
              FlagDoctor.shared.session == nil else { return nil }
        let mode = ForgeLaunchMode.saved(for: id)
        let compatible = ForgeTextures.enabled(GameSettingsFile.value(id, ForgeTextures.key))
        switch mode {
        case .manual:
            return compatible ? Self(tier: nil, compatible: true, recovery: nil) : nil
        case .minimum:
            return Self(tier: .minimum, compatible: compatible, recovery: nil)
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
            return Self(tier: tier, compatible: compatible, recovery: ForgeLaunchRecovery(history: history, tier: tier))
        }
    }
}

struct ForgeLaunchSelector: View {
    let gameID: String
    @State private var mode: ForgeLaunchMode
    @State private var floor: ForgeLaunchTier
    @State private var textures: String?
    @State private var precompile = false
    private var gameDir: URL { Engine.gameDir(gameID) }
    private var precompileArmed: Bool {
        FileManager.default.fileExists(atPath: gameDir.appendingPathComponent(GpuArchivePrepLogic.markerFileName).path)
    }
    @State private var writeFailed = false

    init(gameID: String) {
        self.gameID = gameID
        _mode = State(initialValue: ForgeLaunchMode.saved(for: gameID))
        _textures = State(initialValue: GameSettingsFile.value(gameID, ForgeTextures.key))
        _floor = State(initialValue: ForgeLaunchHistory(gameID).floor)
    }

    private var detail: String {
        switch mode {
        case .automatic:
            return "При достаточном запасе ресурсов сохраняется графика из профиля игры. При нехватке памяти, нагреве или сбое до первого кадра игра запускается с облегчённой графикой."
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
            if mode == .minimum {
                Text("Чтобы применить свои настройки графики и FPS, выбери «Вручную».")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Toggle("Совместимость текстур", isOn: Binding(
                get: { ForgeTextures.enabled(textures) },
                set: { enabled in
                    let value = enabled ? "1" : "0"
                    if GameSettingsFile.set(gameID, ForgeTextures.key, value) {
                        textures = value
                    } else {
                        writeFailed = true
                    }
                }
            ))
            Text("Если части моделей чернеют или исчезают, включи и перезапусти игру. Ожидание шейдеров может вызвать паузы, а текстуры займут больше памяти.")
                .font(.footnote).foregroundStyle(.secondary)
            Toggle("Подготовить шейдеры при следующем запуске", isOn: Binding(
                get: { precompile },
                set: { enabled in
                    if enabled {
                        _ = GpuArchivePrepLogic.armPrecompile(gameDir: gameDir, clearExisting: false)
                    } else {
                        GpuArchivePrepLogic.cancelPrecompile(gameDir: gameDir)
                    }
                    precompile = precompileArmed
                    if precompile != enabled { writeFailed = true }
                }
            ))
            Text("Один раз подготовить известные графические конвейеры до игры. Запуск займёт больше времени и памяти. Существующий кэш сохранится.")
                .font(.footnote).foregroundStyle(.secondary)
            if mode == .automatic && floor != .balanced {
                Button("Сбросить подбор после сбоя") {
                    ForgeLaunchHistory(gameID).reset()
                    floor = .balanced
                }
                .buttonStyle(.borderless)
            }
        }
        .onAppear {
            precompile = precompileArmed
            mode = ForgeLaunchMode.saved(for: gameID)
            textures = GameSettingsFile.value(gameID, ForgeTextures.key)
            floor = ForgeLaunchHistory(gameID).floor
        }
        .alert("Не удалось сохранить режим запуска", isPresented: $writeFailed) {
            Button("Закрыть") {}
        }
    }
}
