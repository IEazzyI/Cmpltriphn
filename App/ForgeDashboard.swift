import SwiftUI
import UniformTypeIdentifiers
import UIKit
import os

extension View {
    func forgeCard() -> some View {
        self.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(red: 0.055, green: 0.096, blue: 0.147).opacity(0.8), in: .rect(cornerRadius: 23))
            .overlay(RoundedRectangle(cornerRadius: 23).strokeBorder(.white.opacity(0.10)))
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
    @State private var exportGame: GameEntry?
    @State private var rebuild: ShelfItem?
    @State private var identity = ExportSettings.identityPresent
    @State private var showAbout = false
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
            if !chain.lastRunWasPlay && !chain.lastRunWasReassembly && (chain.running || chain.lastRC != nil) {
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
            HStack {
                Button(action: advanced) {
                    Label(queue.items.isEmpty ? "Очередь и загрузки" : "Очередь (\(queue.items.count))", systemImage: "list.bullet")
                }
                Spacer()
                Button(action: log) { Label("Журнал", systemImage: "text.alignleft") }
            }.font(.subheadline.weight(.medium))
            ForgeVitals(running: chain.running)
        }
        .sheet(item: $exportGame) { game in ForgeExport(game: game).environmentObject(chain) }
        .sheet(isPresented: $showAbout) { ForgeAbout() }
        .onReceive(NotificationCenter.default.publisher(for: .identityDidChange)) { _ in
            identity = ExportSettings.identityPresent
        }
        .fileImporter(isPresented: $pickingKeys, allowedContentTypes: [.data]) { selection in
            switch selection {
            case .success(let url): importKeys(url)
            case .failure(let error): keyFeedback = error.localizedDescription
            }
        }
        .confirmationDialog("Пересобрать игру?", isPresented: Binding(
            get: { rebuild != nil }, set: { if !$0 { rebuild = nil } }
        ), titleVisibility: .visible, presenting: rebuild) { item in
            Button("Пересобрать") { begin(item) }
            Button("Отмена", role: .cancel) {}
        } message: { item in Text(item.name) }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.3.layers.3d")
                .font(.system(size: 27, weight: .bold))
                .foregroundStyle(.cyan)
                .frame(width: 49, height: 49)
                .glassEffect(.regular.tint(.cyan.opacity(0.13)), in: .rect(cornerRadius: 16))
            VStack(alignment: .leading, spacing: 1) {
                Text("NXForge").font(.system(size: 30, weight: .bold, design: .rounded)).tracking(-1)
                Text("ARM64  /  METAL 4").font(.caption2.monospaced().weight(.semibold)).foregroundStyle(.secondary)
            }
            Spacer()
            Button { showAbout = true } label: { Image(systemName: "info.circle").font(.title3) }
                .buttonStyle(.glass).accessibilityLabel("О компиляторе")
        }
    }

    private var input: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Новая сборка").font(.title3.bold())
            Button(action: pick) {
                Label("Выбрать игру", systemImage: "folder.badge.plus")
                    .font(.headline).frame(maxWidth: .infinity, minHeight: 37)
            }.buttonStyle(.glassProminent).tint(Theme.accent).foregroundStyle(Theme.onAccent)
                .disabled(loadingKeys || chain.running)
                .accessibilityIdentifier("forge-import")
            Text("NSP, XCI, NSZ или NUP. Можно выбрать обновление и DLC вместе с игрой.")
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
            Button {
                shelf.settingsPage = "cles"
                shelf.requestedTab = "Réglages"
            } label: {
                HStack {
                    Image(systemName: "signature")
                    Text("Подпись")
                    Spacer()
                    Text(identity ? "Сертификат P12" : "При установке")
                    Image(systemName: "chevron.right").font(.caption2)
                }.font(.subheadline.weight(.medium)).contentShape(Rectangle())
            }.disabled(loadingKeys || chain.running)
            if let why = DeviceCompat.blockReason {
                Text(why).font(.footnote).foregroundStyle(.orange)
            } else if let warning = signingHint {
                Text(warning).font(.footnote).foregroundStyle(identity ? Color.orange : Color.secondary)
            }
        }.forgeCard()
    }

    private var signingHint: String? {
        let check = CertTeamCheck.evaluate(identityPresent: identity, metadata: CertTeamCheck.loadMetadata())
        switch check.health {
        case .valid: return nil
        case .missing: return "Без P12 доступен экспорт IPA. Для запуска подпиши файл в своём установщике."
        case .expired: return "Срок действия P12 истёк. В настройках замени или убери сертификат перед сборкой."
        case .wrongTeam: return "P12 и установленное приложение подписаны разными командами. Для запуска внутри NXForge выбери сертификат той же команды."
        case .distribution: return "Сертификат для распространения подходит только для экспорта. Для запуска выбери отдельный IPA."
        case .presentUnknown: return "Проверить команду P12 не удалось. Если запуск отклонён, экспортируй IPA и переподпиши его целиком."
        }
    }

    @ViewBuilder private func games(_ rows: [ShelfItem]) -> some View {
        HStack {
            Text("На устройстве").font(.title3.bold())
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
                    Image(systemName: "gamecontroller.fill").font(.title2).foregroundStyle(.cyan)
                        .frame(width: 54, height: 54).background(.cyan.opacity(0.10), in: .rect(cornerRadius: 12))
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
            if let why = item.staleReason { Text(why).font(.footnote).foregroundStyle(.orange) }
            if item.state == .building {
                Label("Идёт сборка", systemImage: "gearshape.2.fill").foregroundStyle(.cyan)
            } else {
                if hasFile && !ready {
                    Text("Добавь prod.keys со своей консоли.").font(.footnote).foregroundStyle(.orange)
                }
                HStack {
                    if let game = item.game, game.built, item.staleReason == nil {
                        Button { exportGame = game } label: {
                            Label("Экспорт IPA", systemImage: "square.and.arrow.up")
                        }.buttonStyle(.borderedProminent).disabled(busy)
                    }
                    if hasFile {
                        Button {
                            if item.game?.built == true && item.state != .paused && !chain.running {
                                rebuild = item
                            } else { begin(item) }
                        } label: {
                            Text(chain.running ? "В очередь" : (item.state == .paused ? "Продолжить" :
                                    (item.game?.built == true ? "Пересобрать" : "Скомпилировать")))
                                .frame(minHeight: 28)
                        }.buttonStyle(.bordered)
                            .disabled(!ready || !DeviceCompat.canRun || loadingKeys || IPAExport.isExporting ||
                                      (chain.running && item.state == .paused))
                    }
                }.font(.subheadline.weight(.semibold))
            }
        }.forgeCard()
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
                try Engine.installProdKeys(bytes, reason: "NXForge")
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
            if let name = chain.currentContainer { Text(name).font(.footnote).lineLimit(2) }
            if chain.running {
                let f = ForgeRules.fraction(chain.stageFraction)
                if chain.stageCount > 0 {
                    LabeledContent("Этап \(chain.stageIndex) из \(chain.stageCount)", value: f.formatted(.percent.precision(.fractionLength(0))))
                    ProgressView(value: f)
                } else { ProgressView() }
                Text(chain.stageText).font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Button("Пауза") { chain.stop(cancel: false) }.disabled(chain.stopRequest > 0)
                    Spacer()
                    Button("Отменить", role: .destructive, action: cancel)
                }.buttonStyle(.bordered)
            } else if chain.lastRC == 0 {
                Text("Выбери «Экспорт IPA» на карточке собранной игры.").font(.footnote)
            } else if !chain.lastResult.isEmpty {
                Text(LogRedactor.redact(chain.lastResult)).font(.footnote).textSelection(.enabled)
            }
            if let last = chain.lines.last {
                Text(LogRedactor.redact(String(last.suffix(400)))).font(.caption.monospaced())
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
                Section("NXForge 0.1") {
                    Text("Собирает совместимые игры на устройстве. Используй свои резервные копии. Игры и ключи в комплект не входят.")
                    Text("Готовые IPA находятся в папке NXForge → Exports. Доступность запуска зависит от профиля игры, памяти и подписи iOS.")
                    Text("Сборка 0.2.6 iBuilderNX • nxnative / NX2Apple")
                }
                Section("Исходники и лицензии") {
                    Link("NXForge", destination: URL(string: "https://github.com/IEazzyI/Cmpltriphn")!)
                    Link("iBuilderNX · Absenti", destination: URL(string: "https://github.com/Absenti/iBuilder/tree/v0.2.6")!)
                    Link("Компоненты и авторы", destination: URL(string: "https://github.com/IEazzyI/Cmpltriphn/tree/main/Licenses")!)
                }
            }.navigationTitle("О компиляторе").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Готово") { dismiss() } }
        }
    }
}
