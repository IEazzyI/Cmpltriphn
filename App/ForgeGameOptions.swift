import SwiftUI

private enum ForgeOption: String, CaseIterable, Identifiable {
    case network = "lan_play"
    case counter = "show_fps"
    case haptics = "phone_haptics"
    case mute = "audio_mute"
    case frameRate = "fps"
    case mode
    case picture
    case memory = "low_memory"
    case thermal = "thermal_cap"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .network: return "Игра по локальной сети"
        case .counter: return "Счётчик FPS"
        case .haptics: return "Вибрация телефона"
        case .mute: return "Отключить звук"
        case .frameRate: return "Частота кадров"
        case .mode: return "Режим консоли"
        case .picture: return "Масштаб экрана"
        case .memory: return "Экономия памяти GPU"
        case .thermal: return "Ограничение при нагреве"
        }
    }

    var fallback: String {
        switch self {
        case .network, .mute: return "0"
        case .counter, .haptics: return "1"
        case .picture: return "fit"
        default: return "auto"
        }
    }

    func choices(for gameID: String) -> [(key: String, label: String)] {
        switch self {
        case .frameRate:
            var rates = [("auto", "Как в игре"), ("30", "30 FPS")]
            if GameSettingsFile.supports40(gameID) { rates.append(("40", "40 FPS")) }
            return rates + [("60", "60 FPS")]
        case .mode:
            return [("auto", "Авто"), ("handheld", "Портативный"), ("docked", "Док-станция")]
        case .picture:
            return [("fit", "Вписать"), ("fill", "Заполнить"), ("stretch", "Растянуть")]
        case .memory, .thermal:
            return [("auto", "Авто"), ("1", "Вкл."), ("0", "Выкл.")]
        default:
            return []
        }
    }

    func visibilityKey(_ gameID: String) -> String {
        "forge.visible.\(gameID).\(rawValue)"
    }
}

struct ForgeGameOptions: View {
    let gameID: String
    let name: String
    let busy: Bool
    @State private var open = false
    @State private var editButtons = false
    @State private var resetRequested = false
    @State private var writeFailed = false
    @State private var revision = 0

    var body: some View {
        Button { open = true } label: {
            Label("Настройки игры", systemImage: "slider.horizontal.3")
        }
        .disabled(busy)
        .sheet(isPresented: $open) {
            NavigationStack {
                Form {
                    Section {
                        Button {
                            editButtons = true
                        } label: {
                            Label("Расположение кнопок", systemImage: "gamecontroller")
                        }
                        .disabled(busy)
                        NavigationLink("Выбрать настройки") {
                            Form {
                                Section {
                                    ForEach(ForgeOption.allCases) { option in
                                        ForgeOptionVisibility(option: option, gameID: gameID)
                                    }
                                } footer: {
                                    Text("Скрытые параметры продолжают действовать. Список сохраняется отдельно для каждой игры.")
                                }
                            }
                            .navigationTitle("Показывать в списке")
                        }
                    } header: {
                        Text(name)
                    } footer: {
                        Text("Изменения сохраняются сразу. Для отдельной IPA повтори экспорт и установку игры.")
                    }
                    Section {
                        ForgeLaunchSelector(gameID: gameID).id(revision)
                    }
                    .disabled(busy)
                    Section {
                        ForEach(ForgeOption.allCases) { option in
                            ForgeOptionRow(option: option, gameID: gameID, writeFailed: $writeFailed)
                        }
                    }
                    .id(revision)
                    .disabled(busy)
                    Section {
                        Button("Вернуть значения профиля", role: .destructive) { resetRequested = true }
                            .disabled(busy)
                    }
                }
                .navigationTitle("Настройки игры")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Готово") { open = false } }
                .fullScreenCover(isPresented: $editButtons) {
                    TouchLayoutEditor(name: name, titleId: gameID)
                }
                .confirmationDialog("Сбросить все параметры этого экрана, включая скрытые?",
                                    isPresented: $resetRequested, titleVisibility: .visible) {
                    Button("Сбросить", role: .destructive) {
                        guard !busy else { return }
                        let keys = ForgeOption.allCases.map(\.rawValue) + [ForgeLaunchMode.settingKey, ForgeTextures.key]
                        if GameSettingsFile.remove(gameID, keys: keys) {
                            GpuArchivePrepLogic.cancelPrecompile(gameDir: Engine.gameDir(gameID))
                            ForgeLaunchHistory(gameID).reset()
                            revision += 1
                        } else {
                            writeFailed = true
                        }
                    }
                    Button("Отмена", role: .cancel) {}
                }
                .alert("Не удалось сохранить настройки", isPresented: $writeFailed) {
                    Button("Закрыть") {}
                }
            }
        }
    }
}

private struct ForgeOptionVisibility: View {
    let option: ForgeOption
    @AppStorage private var visible: Bool

    init(option: ForgeOption, gameID: String) {
        self.option = option
        _visible = AppStorage(wrappedValue: true, option.visibilityKey(gameID))
    }

    var body: some View {
        Toggle(option.title, isOn: $visible)
    }
}

private struct ForgeOptionRow: View {
    let option: ForgeOption
    let gameID: String
    @Binding var writeFailed: Bool
    @AppStorage private var visible: Bool
    @State private var value: String

    init(option: ForgeOption, gameID: String, writeFailed: Binding<Bool>) {
        self.option = option
        self.gameID = gameID
        _writeFailed = writeFailed
        _visible = AppStorage(wrappedValue: true, option.visibilityKey(gameID))
        _value = State(initialValue: GameSettingsFile.effective(gameID, option.rawValue)?.value ?? option.fallback)
    }

    private func save(_ newValue: String) {
        guard GameSettingsFile.accepts(key: option.rawValue, value: newValue),
              GameSettingsFile.set(gameID, option.rawValue, newValue) else {
            writeFailed = true
            return
        }
        value = newValue
    }

    var body: some View {
        if visible {
            let choices = option.choices(for: gameID)
            if choices.isEmpty {
                Toggle(option.title, isOn: Binding(
                    get: { value == "1" },
                    set: { save($0 ? "1" : "0") }
                ))
                if option == .network && value == "1" {
                    Text("Подключи оба устройства к одной сети Wi-Fi и разреши игре доступ к локальной сети. В игре выбери LAN или локальную беспроводную игру.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Picker(option.title, selection: Binding(get: { value }, set: { save($0) })) {
                    ForEach(choices.indices, id: \.self) { index in
                        Text(choices[index].label).tag(choices[index].key)
                    }
                    if !choices.contains(where: { $0.key == value }) {
                        Text("Текущее значение · \(value)").tag(value)
                    }
                }
            }
        }
    }
}
