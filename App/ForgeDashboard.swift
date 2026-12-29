import SwiftUI
import UniformTypeIdentifiers
import UIKit
import os

extension View {
    func forgeCard() -> some View {
        self.reactorPanel()
    }
}

/// Uses the same library, queue and runner as the game sheets. No second build
/// session can write to the active slot while an export is being assembled.
struct ForgeDashboard: View {
    let items: [ShelfItem]
    let pick: () -> Void
    let advanced: () -> Void
    let cancel: () -> Void
    let log: () -> Void
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var shelf: Shelf
    @EnvironmentObject private var chain: ChainRunner
    @EnvironmentObject private var queue: BuildQueue
    @State private var pickingKeys = false
    @State private var loadingKeys = false
    @State private var keyFeedback: String?
    @State private var destination: ClassicTarget?
    @State private var exportGame: GameEntry?
    @State private var rebuild: ShelfItem?
    @State private var showAbout = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var widthClass
    private var actions: AnyLayout {
        if widthClass == .compact || typeSize.isAccessibilitySize {
            return AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
        }
        return AnyLayout(HStackLayout(spacing: 12))
    }
    @State private var filter = ""

    private var local: [ShelfItem] {
        items.filter {
            !$0.isCompanion && ($0.importEntry != nil || $0.external != nil || $0.game?.built == true)
        }
    }

    var body: some View {
        let rows = local
        VStack(alignment: .leading, spacing: 18) {
            header
            if !chain.lastRunWasPlay && (chain.running || chain.lastRC != nil) {
                ForgeRunCard(cancel: cancel, log: log)
            }
            input
            if let notice = shelf.notice ?? queue.notice {
                Button { shelf.notice = nil; queue.notice = nil } label: {
                    HStack { Text(notice).multilineTextAlignment(.leading); Spacer(); Image(systemName: "xmark") }
                        .font(.footnote)
                }
            }
            if !rows.isEmpty { games(rows) }
            actions {
                Button(action: advanced) {
                    Label(queue.items.isEmpty ? "Очередь и загрузки" : "Очередь (\(queue.items.count))", systemImage: "list.bullet")
                }
                Button(action: log) { Label("Журнал", systemImage: "text.alignleft") }
            }.font(.subheadline.weight(.medium))
            ForgeVitals(running: chain.running)
        }
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .sheet(item: $exportGame) { game in ForgeExport(game: game, classicTarget: destination).environmentObject(chain) }
        .sheet(isPresented: $showAbout) { ForgeAbout() }
        .fileImporter(isPresented: $pickingKeys, allowedContentTypes: [.data]) { selection in
            switch selection {
            case .success(let url): importKeys(url)
            case .failure(let error): keyFeedback = error.localizedDescription
            }
        }
        .confirmationDialog("Пересобрать игру?", isPresented: Binding(
            get: { rebuild != nil }, set: { if !$0 { rebuild = nil } }
        ), titleVisibility: .visible, presenting: rebuild) { item in
            if quickBlocker(item) == nil {
                Button("Быстро · только движок") { refreshHost(item) }
            }
            if canBuildFromSource(item) {
                Button("Полная пересборка") { rebuildFromSource(item) }
            }
            Button("Отмена", role: .cancel) {}
        } message: { item in
            Text(rebuildDetails(item))
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            ReactorMark()
            VStack(alignment: .leading, spacing: 1) {
                Text("NXForgeGG").font(.system(size: 30, weight: .bold, design: .rounded)).tracking(-1).lineLimit(1).minimumScaleFactor(0.65)
                Text("Сборка игр Switch").font(.caption2.monospaced().weight(.semibold)).foregroundStyle(.secondary)
            }
            Spacer()
            Button { showAbout = true } label: { Image(systemName: "info.circle").font(.title3) }
                .buttonStyle(.glass).accessibilityLabel("О компиляторе")
        }
    }

    private var input: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("1. Выбери файлы").font(.title3.bold())
            if !library.keysPresent {
                Text("Для NSP, XCI и NSZ добавь prod.keys со своей консоли. Для NUP и портов ключи не нужны.")
                    .font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
            Button(action: pick) {
                Label("Выбрать игру", systemImage: "folder.badge.plus")
                    .font(.headline).frame(maxWidth: .infinity, minHeight: 37)
            }.buttonStyle(.glassProminent).tint(Theme.accent).foregroundStyle(Theme.onAccent)
                .disabled(loadingKeys || chain.running || IPAExport.isExporting)
                .accessibilityIdentifier("forge-import")
            Text("Выбери образ игры, файл NRO или папку порта со всеми ресурсами. Формат определится автоматически.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            Button { pickingKeys = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: library.keysPresent ? "checkmark.shield.fill" : "key.fill")
                        .foregroundStyle(library.keysPresent ? Color.mint : Color.orange)
                    Text("prod.keys").font(.subheadline.monospaced())
                    Spacer()
                    Text(loadingKeys ? "Проверка…" : (library.keysPresent ? "Заменить" : "Добавить"))
                    Image(systemName: "chevron.right").font(.caption2)
                }.font(.subheadline.weight(.medium)).contentShape(Rectangle())
            }.disabled(loadingKeys || chain.running || IPAExport.isExporting)
            if let keyFeedback { Text(keyFeedback).font(.footnote) }
            if local.isEmpty {
                Text("2. Нажми «Скомпилировать» под названием игры.\n3. После сборки выбери «Экспорт IPA».")
                    .font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
            if let why = DeviceCompat.blockReason {
                Label("Сборка недоступна. Требуются iOS или iPadOS 26 и поддержка Metal 4.", systemImage: "exclamationmark.triangle")
                    .font(.subheadline).foregroundStyle(.orange)
                DisclosureGroup("Техническая причина") { Text(why).font(.footnote) }
            }
        }.forgeCard()
    }


    @ViewBuilder private func games(_ rows: [ShelfItem]) -> some View {
        HStack {
            Text("2. Сборка и экспорт").font(.title3.bold())
            Spacer()
            Text("\(rows.count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        }
        if rows.count > 4 || !filter.isEmpty {
            TextField("Поиск по играм", text: $filter).textFieldStyle(.roundedBorder)
        }
        let shown = rows.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }
        if shown.isEmpty { Text("Ничего не найдено").foregroundStyle(.secondary) }
        LazyVStack(spacing: 12) {
            ForEach(shown) { item in card(item) }
        }
    }

    private func card(_ item: ShelfItem) -> some View {
        let hasFile = item.importEntry != nil || item.external != nil
        let ready = item.kind.uppercased() == "NUP" || library.keysPresent
        let busy = chain.running || IPAExport.isExporting || loadingKeys || queue.autostart
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if let data = item.icon, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFill().frame(width: 54, height: 54)
                        .clipShape(.rect(cornerRadius: 12))
                } else {
                    Image(systemName: "gamecontroller.fill").font(.title2).foregroundStyle(Theme.accent)
                        .frame(width: 54, height: 54).background(Theme.accent.opacity(0.10), in: .rect(cornerRadius: 12))
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name).font(.headline).lineLimit(2)
                    Text([item.kind, item.size > 0 ? byteText(item.size) : "", item.extras ?? ""]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Button { shelf.sheet = item } label: { Image(systemName: "ellipsis.circle").font(.title2) }
                    .accessibilityLabel("Параметры игры")
            }
            if let game = item.game, game.built {
                ForgeGameOptions(gameID: game.id, name: item.name, busy: busy)
                    .id(game.id)
            }
            if let why = item.staleReason { Text(why).font(.footnote).foregroundStyle(.orange) }
            if item.state == .building {
                Label("Идёт сборка", systemImage: "gearshape.2.fill").foregroundStyle(Theme.accent)
            } else {
                if hasFile && !ready {
                    Text("Добавь prod.keys со своей консоли.").font(.footnote).foregroundStyle(.orange)
                }
                actions {
                    if let game = item.game, game.built, item.staleReason == nil {
                        Text("3. Сохрани IPA без подписи в NXForgeGG → Exports.").font(.footnote)
                        Button { destination = nil; exportGame = game } label: {
                            Label("Экспорт IPA", systemImage: "square.and.arrow.up")
                        }.buttonStyle(.borderedProminent).disabled(busy)
                    }
                    if item.game?.built == true && item.state != .paused && !chain.running {
                        Button("Пересобрать") { rebuild = item }
                            .buttonStyle(.bordered)
                            .disabled(busy || !DeviceCompat.canRun)
                    } else if hasFile {
                        Button { begin(item) } label: {
                            Text(chain.running ? "В очередь" : (item.state == .paused ? "Продолжить" : "Скомпилировать"))
                                .frame(minHeight: 28)
                        }.buttonStyle(.bordered)
                            .disabled(!ready || !DeviceCompat.canRun || loadingKeys || IPAExport.isExporting ||
                                      (chain.running && (item.state == .paused || chain.lastRunWasReassembly)))
                    }
                }.font(.subheadline.weight(.semibold))
                if item.state != .paused {
                    ForgeRangeCheck(enabled: hasFile && ready && DeviceCompat.canRun && !busy,
                                    built: item.game?.built == true && item.staleReason == nil,
                                    title: item.game?.id, busy: busy, export: { target in
                        guard let game = item.game, game.built, !busy, item.staleReason == nil else { return }
                        destination = target
                        exportGame = game
                    }) {
                        if item.game?.built == true { rebuild = item }
                        else { begin(item) }
                    }
                }
            }
        }.forgeCard()
    }

    private func canBuildFromSource(_ item: ShelfItem) -> Bool {
        (item.importEntry != nil || item.external != nil) &&
            (item.kind.uppercased() == "NUP" || library.keysPresent)
    }

    private func quickBlocker(_ item: ShelfItem) -> String? {
        guard let game = item.game, game.built, !game.id.isEmpty else {
            return "Сначала скомпилируй игру."
        }
        if item.previousEngineOtherChain || item.staleReason != nil {
            return "Для этой версии движка нужна полная пересборка."
        }
        if item.state == .paused || chain.pausedContainer != nil {
            return "Для быстрой сборки сначала заверши приостановленную задачу."
        }
        if Mods.rebuildNeeded(titleId: game.id) {
            return "Чтобы применить изменения модов, нужна полная пересборка."
        }
        return nil
    }

    private func rebuildDetails(_ item: ShelfItem) -> String {
        let quick = quickBlocker(item) ?? "Быстрая сборка обновит движок и сохранит модули игры и шейдеры."
        let full: String
        if item.importEntry == nil && item.external == nil {
            full = "Для полной пересборки снова выбери исходный файл игры."
        } else if !canBuildFromSource(item) {
            full = "Для полной пересборки добавь prod.keys."
        } else {
            full = "Полная сборка обработает исходную игру, найденное обновление и DLC."
        }
        return [item.name, quick, full].joined(separator: "\n\n")
    }

    private func rebuildFromSource(_ selected: ShelfItem) {
        guard let item = local.first(where: { $0.id == selected.id }),
              item.game?.id == selected.game?.id, canBuildFromSource(item),
              item.state != .paused, !loadingKeys, !queue.autostart, !chain.running else {
            shelf.notice = "Состояние игры изменилось. Проверь исходный файл и очередь."
            return
        }
        if let reason = ChainRunner.startBlocker {
            shelf.notice = reason
            return
        }
        begin(item)
    }

    private func refreshHost(_ selected: ShelfItem) {
        guard let item = local.first(where: { $0.id == selected.id }),
              let game = item.game, game.id == selected.game?.id else {
            shelf.notice = "Карточка игры изменилась. Выбери игру ещё раз."
            return
        }
        guard !chain.running, !queue.autostart, !loadingKeys, DeviceCompat.canRun else {
            shelf.notice = "Сейчас быстрая сборка недоступна."
            return
        }
        if let reason = ChainRunner.startBlocker ?? quickBlocker(item) {
            shelf.notice = reason
            return
        }
        shelf.notice = nil
        chain.reassembleHost(for: game.id) { _ in
            library.refresh()
        }
    }

    private func begin(_ item: ShelfItem) {
        if item.state == .paused {
            shelf.resume(item, library: library, chain: chain, queue: queue)
        } else {
            shelf.build(item, library: library, chain: chain, queue: queue)
        }
    }

    private func importKeys(_ url: URL) {
        guard !chain.running && !IPAExport.isExporting && !loadingKeys else { return }
        loadingKeys = true
        keyFeedback = nil
        Task {
            defer { loadingKeys = false }
            do {
                let bytes = try await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try ForgeRules.boundedRead(url)
                }.value
                guard !chain.running && !IPAExport.isExporting else {
                    keyFeedback = "Дождись завершения операции и повтори импорт."
                    return
                }
                try Engine.installProdKeys(bytes, reason: "NXForgeGG")
                NotificationCenter.default.post(name: Engine.prodKeysDidChange, object: nil)
                library.refresh()
                keyFeedback = "Файл принят движком и сохранён на устройстве."
            } catch {
                keyFeedback = "Не удалось прочитать prod.keys. Проверь формат файла и доступ к нему."
            }
        }
    }
}

private struct ForgeRunCard: View {
    let cancel: () -> Void
    let log: () -> Void
    @EnvironmentObject private var chain: ChainRunner

    private var status: String {
        if chain.lastRunWasReassembly {
            if chain.running { return "Обновление движка…" }
            return chain.lastRC == 0 ? "Движок обновлён" : "Ошибка обновления движка"
        }
        if chain.running { return chain.stopRequest > 0 ? "Остановка…" : "Компиляция" }
        if chain.pausedContainer != nil { return "Сборка приостановлена" }
        if chain.lastRC == 0 { return "Сборка завершена" }
        return "Сборка остановлена"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(status).font(.headline)
                Spacer()
                Button(action: log) { Image(systemName: "text.alignleft") }.accessibilityLabel("Журнал сборки")
            }
            if let name = (chain.lastRunWasReassembly ? chain.lastRunGameID : chain.currentContainer) {
                Text(name).font(.footnote).lineLimit(2)
            }
            if chain.running && chain.lastRunWasReassembly {
                ProgressView()
                Text(ForgeRussian.display(chain.stageText)).font(.footnote)
            } else if chain.running {
                let f = ForgeRules.fraction(chain.stageFraction)
                if chain.stageCount > 0 {
                    ReactorGauge(fraction:f, value:f.formatted(.percent.precision(.fractionLength(0))), caption:"Этап \(chain.stageIndex) из \(chain.stageCount)",large:true)
                        .frame(maxWidth:.infinity)
                } else { ProgressView() }
                Text(ForgeRussian.display(chain.stageText)).font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Button("Пауза") { chain.stop(cancel: false) }.disabled(chain.stopRequest > 0)
                    Spacer()
                    Button("Отменить", role: .destructive, action: cancel)
                }.buttonStyle(.bordered)
            } else if chain.lastRC == 0 {
                Text("Выбери «Экспорт IPA» на карточке собранной игры.").font(.footnote)
            } else if !chain.lastResult.isEmpty {
                Text(ForgeRussian.display(LogRedactor.redact(chain.lastResult))).font(.footnote).textSelection(.enabled)
            }
            if let skipped = chain.lines.last(where: { $0.contains("nup: DLC") && $0.contains("пропущено") }) {
                Text(ForgeRussian.display(LogRedactor.redact(skipped))).font(.footnote).foregroundStyle(.orange)
            }
            if !chain.running, let rc = chain.lastRC, rc != 0,
               let detail = chain.lines.last(where: { $0.contains("FAILED:") || $0.contains("LZ4B:") }) {
                Text(ForgeRussian.display(LogRedactor.redact(String(detail.suffix(400))))).font(.footnote)
                    .foregroundStyle(.orange).textSelection(.enabled)
            } else if let last = chain.lines.last {
                Text(ForgeRussian.display(LogRedactor.redact(String(last.suffix(400))))).font(.caption.monospaced())
                    .foregroundStyle(.secondary).lineLimit(3)
            }
        }.forgeCard()
    }
}

private struct ForgeVitals: View {
    let running: Bool
    var body: some View {
        TimelineView(.periodic(from: .now, by: running ? 3 : 15)) { _ in
            let state = BuildHeat.state
            VStack(spacing: 9) {
                LabeledContent("Свободно на устройстве", value: byteText(Engine.freeBytes))
                LabeledContent("ОЗУ доступно процессу", value: byteText(Int64(clamping: os_proc_available_memory())))
                LabeledContent("Нагрев", value: ForgeRules.thermal(state))
                    .foregroundStyle(state >= 2 ? Color.orange : Color.mint)
                if SigningInspector.current.hasIncreasedMemoryLimit == false {
                    Text("Установщик снял расширенный лимит ОЗУ. Большие игры могут закрываться.")
                        .font(.footnote).foregroundStyle(.orange)
                }
            }.font(.footnote.monospacedDigit()).forgeCard()
        }
    }
}

private struct ForgeAbout: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                Section("NXForgeGG \(version)") {
                    Text("Собирает совместимые игры на устройстве. Используй свои резервные копии. Игры и ключи в комплект не входят.")
                    Text("Готовые IPA находятся в папке NXForgeGG → Exports. Доступность запуска зависит от профиля игры, памяти и подписи iOS.")
                }
                Section("Исходники и лицензии") {
                    Link("NXForgeGG", destination: URL(string: "https://github.com/IEazzyI/Cmpltriphn")!)
                    Link("Компоненты и авторы", destination: URL(string: "https://github.com/IEazzyI/Cmpltriphn/tree/main/Licenses")!)
                }
            }.navigationTitle("О компиляторе").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Готово") { dismiss() } }
        }
    }
}

private struct ForgeRangeCheck: View {
    let enabled: Bool
    let built: Bool
    let title: String?
    let busy: Bool
    let export: (ClassicTarget) -> Void
    let start: () -> Void
    @State private var classic = false
    @State private var a = 14
    @State private var b = 19
    @State private var x = 26
    @State private var y = 27

    private func menu(_ title: String, _ prefix: String, _ values: [Int], _ value: Binding<Int>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Picker(title, selection: value) {
                ForEach(values, id: \.self) { n in
                    Text(prefix + (prefix == "iOS " && n == 16 ? "16.1" : String(n))).tag(n)
                }
            }.pickerStyle(.menu).labelsHidden().accessibilityLabel(prefix + " " + title)
        }
    }

    var body: some View {
        let range = ForgeRange(a,b,x,y)
        DisclosureGroup("Выбрать диапазон чипов и iOS") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Движок", selection: $classic) {
                    Text("Основной").tag(false)
                    Text("Для старых iPhone").tag(true)
                }.pickerStyle(.segmented)
                    .onChange(of: classic) { _, selected in
                        a = selected ? 11 : 14
                        b = selected ? 13 : 19
                        x = selected ? 16 : 26
                        y = selected ? 17 : 27
                    }
                menu("Чип от", "A", Array(11...19), $a)
                menu("Чип до", "A", Array(11...19), $b)
                Divider()
                menu("Система от", "iOS ", [16,17,18,26,27], $x)
                menu("Система до", "iOS ", [16,17,18,26,27], $y)
                Text(range.summary.replacingOccurrences(of: "iOS 16", with: "iOS 16.1")).font(.headline)
                if classic {
                    if range.chips.contains(13) {
                        Text("Для iPhone 11 выбери A13 и минимум iOS 16.1 или 17.0 в зависимости от установленной системы. Запуск на устройстве пока не подтверждён.").font(.footnote)
                    }
                    Text("На iPhone • Hades 1.0.38233 (v589824)").font(.headline)
                    Text("Экспериментальный плеер. Для A11 выбери iOS 16.1. Верхняя граница не запрещает установку на новые устройства. Запуск на A11 не проверен.")
                    if let target = ClassicTarget.resolve(range) {
                        if !FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appendingPathComponent("Classic/0100535012974000/player.z").path) {
                            Text("В этой сборке нет движка для старых iPhone.").foregroundStyle(.orange)
                        } else if let title, title.uppercased() != ClassicTarget.title {
                            Text("Для этой игры пока нет профиля для старых iPhone.").foregroundStyle(.orange)
                        } else if built {
                            Button("Экспорт для iOS " + target.rawValue + "+") { export(target) }
                                .buttonStyle(.borderedProminent).disabled(busy)
                        } else {
                            Text("Сначала подготовь модули игры, затем открой «Для старых iPhone» и выбери экспорт.")
                            Button("Подготовить модули") { start() }
                                .buttonStyle(.bordered).disabled(!enabled)
                        }
                        DisclosureGroup("Другие игры через Mac") {
                            let code = "nx1-\(range.chips.lowerBound)-\(range.chips.upperBound)-\(range.systems.lowerBound)-\(range.systems.upperBound)"
                            ShareLink(item: code) { Label("Передать код профиля", systemImage: "square.and.arrow.up") }
                            Text(code).font(.caption.monospaced()).textSelection(.enabled)
                            Link("Инструкция", destination: URL(string: "https://github.com/IEazzyI/Cmpltriphn/blob/main/Classic.md")!)
                        }
                    } else {
                        Text(range.chips.lowerBound == 11 ? "Для A11 нужна нижняя граница iOS 16.1." : "Для старых iPhone выбери нижнюю границу 16.1 или 17.").foregroundStyle(.orange)
                    }
                } else {
                if range.chips.lowerBound < 14 {
                    Text("Для A11–A13 нужен другой движок. Текущий требует Metal 4 и чип от A14.").foregroundStyle(.orange)
                }
                if range.systems.lowerBound < 26 {
                    Text("Для запуска игры нужна iOS 26 или новее.").foregroundStyle(.orange)
                }
                if range.supported {
                    Text("Минимальные требования соблюдены. Запуск игры зависит от памяти, профиля и подписи.")
                }
                Text("Границы можно выбирать в любом порядке. Проверка не меняет IPA и не ограничивает установку на новые устройства. Кнопка выше запускает обычную сборку.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button(built ? "Пересобрать после проверки" : "Собрать после проверки", action: start)
                    .buttonStyle(.borderedProminent).disabled(!enabled || !range.supported)
                }
            }.padding(.top, 8)
        }.font(.subheadline)
    }
}
