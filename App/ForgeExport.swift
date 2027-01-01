import SwiftUI

/// Quick export always requests shaders and a complete RomFS. The engine's regular
/// export sheet remains available for split data and referenced NUP containers.
struct ForgeExport: View {
    let game: GameEntry
    var classicTarget: ClassicTarget? = nil
    var findPort: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var chain: ChainRunner
    @StateObject private var writer = IPAExport()
    @State private var signing: ExportSettings.Signing = .adhoc
    @State private var loading = true
    @State private var advanced = false
    @State private var approveReplace = false
    @State private var receipt: ForgeRules.Receipt?
    @State private var available: Int64 = 0
    @State private var issue: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(game.name).font(.title2.bold())
                    if let target = classicTarget {
                        Text("Для старых iPhone • iOS " + target.rawValue + "+").font(.headline)
                        Text("Отдельный IPA без подписи. Основная сборка и её сохранения останутся на месте. Для запуска нужна подпись.").font(.footnote)
                    }
                    if let file = writer.result {
                        finished(file)
                    } else if writer.running {
                        progress
                    } else if loading {
                        ProgressView("Проверяем файлы игры…")
                    } else if let error = writer.planError {
                        Label(ForgeRussian.display(error), systemImage: "exclamationmark.triangle")
                        if let findPort, error.localizedCaseInsensitiveContains("NRO") {
                            Button("Найти NRO и ресурсы") { findPort(); dismiss() }
                        }
                        Button("Повторить") { Task { await load() } }
                    } else if let plan = writer.plan {
                        planView(plan)
                    }
                    if let error = issue ?? writer.failure {
                        Text(ForgeRussian.display(error)).foregroundStyle(.orange).textSelection(.enabled)
                    }
                    if classicTarget == nil && !loading && !writer.running && writer.result == nil {
                        DisclosureGroup("Права и другие варианты") {
                            ForgePermissions(id: game.id)
                            Button("Расширенный экспорт") { advanced = true }
                        }
                    }
                }.frame(maxWidth: 600, alignment: .leading).padding(22)
            }
            .navigationTitle("Экспорт IPA").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }.disabled(writer.running || loading)
                }
            }
        }
        .interactiveDismissDisabled(writer.running || loading)
        .task(id: signing) { await load() }
        .sheet(isPresented: $advanced, onDismiss: { Task { await load() } }) {
            ExportSheet(game: game)
        }
        .confirmationDialog("Заменить предыдущий IPA этой игры?", isPresented: $approveReplace, titleVisibility: .visible) {
            Button("Заменить IPA", role: .destructive) { start(replace: true) }
            Button("Отмена", role: .cancel) {}
        }
    }

    private func load() async {
        loading = true
        issue = nil
        writer.classicTarget = classicTarget
        await writer.loadPlan(game: game, signing: signing)
        available = Engine.freeBytes
        loading = false
    }

    private func start(replace: Bool = false) {
        guard let p = writer.plan, !chain.running, !IPAExport.isExporting, !loading else {
            issue = "Дождись завершения текущей операции."
            return
        }
        guard let error = blocker(p, free: Engine.freeBytes) else {
            if !replace && FileManager.default.fileExists(atPath: p.ipa) {
                approveReplace = true
                return
            }
            issue = nil
            writer.start(game: game, signing: signing, embed: p.romfsKind == "descriptor2" || p.romfsKind == "descriptor1")
            return
        }
        issue = error
    }

    private func blocker(_ p: ExportPlanInfo, free: Int64) -> String? {
        switch ForgeRules.ImageMode(p.romfsKind) {
        case .unknown: return "Формат образа пока не поддерживается быстрым экспортом."
        case .nup:
            if p.romfsImageLen <= 0 { return "Нет данных игры. Пересобери порт." }
        case .materialize:
            if !Engine.keysPresent { return "Для сборки полного образа нужно добавить prod.keys." }
            if p.romfsImageLen <= 0 { return "Не удалось определить размер полного образа." }
        case .stored: break
        }
        if !ForgeRules.enoughSpace(free: free, needed: p.totals(embedding: true).needed) {
            return "Для временных файлов и IPA требуется больше места. Освободи память и обнови расчёт."
        }
        return nil
    }

    @ViewBuilder private func planView(_ p: ExportPlanInfo) -> some View {
        let sizes = p.totals(embedding: true)
        VStack(spacing: 12) {
            LabeledContent("Файл IPA, примерно", value: byteText(sizes.total))
            LabeledContent("Нужно при сборке", value: byteText(sizes.needed))
            LabeledContent("Свободно", value: byteText(available))
        }.font(.subheadline.monospacedDigit()).forgeCard()
        if p.romfsKind == "descriptor1" {
            Text("Данные из NUP войдут в IPA. Файл NUP нужен до конца экспорта.").font(.subheadline)
        }
        if sizes.total > 4 << 30 {
            Text("Размер больше 4 ГБ. Установщик должен поддерживать ZIP64.").foregroundStyle(.orange)
        }
        Text("IPA без подписи. При установке подпиши приложение и вложенные библиотеки.")
            .font(.footnote).foregroundStyle(.secondary)
        ForEach(Array(p.warnings.enumerated()), id: \.offset) { row in
            Text(ForgeRussian.display(row.element)).font(.footnote).foregroundStyle(.orange)
        }
        if let reason = blocker(p, free: available) {
            Text(ForgeRussian.display(reason)).foregroundStyle(.orange)
            Button("Обновить расчёт") { Task { await load() } }
        } else {
            Button { start() } label: {
                Label("Собрать IPA с данными", systemImage: "shippingbox.fill")
                    .frame(maxWidth: .infinity, minHeight: 36)
            }.buttonStyle(.borderedProminent).disabled(chain.running)
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 16) {
            let f = ForgeRules.fraction(writer.fraction)
            LabeledContent(ForgeRussian.display(writer.phase), value: f.formatted(.percent.precision(.fractionLength(0))))
            ProgressView(value: f)
            Text("Оставь приложение открытым до завершения экспорта.").foregroundStyle(.secondary)
            Button("Отменить экспорт", role: .destructive) { writer.cancel() }
        }
    }

    @ViewBuilder private func finished(_ file: URL) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            switch receipt {
            case nil: ProgressView("Читаем манифест IPA…")
            case .complete: Label("Образ и шейдеры внутри IPA", systemImage: "checkmark.seal.fill").foregroundStyle(.mint)
            case .externalData: Text("Манифест указывает на внешние данные. Сохрани исходные файлы.").foregroundStyle(.orange)
            case .missingShaders: Text("Данные игры внутри IPA. Готовые шейдеры не подтверждены.").foregroundStyle(.orange)
            case .mismatch, .unreadable: Text("Не удалось подтвердить игру в архиве. Повтори экспорт перед установкой.").foregroundStyle(.orange)
            }
            Text(file.lastPathComponent).bold().textSelection(.enabled)
            Text("Файлы → NXForgeGG → Exports" + (classicTarget.map { " → " + $0.folder } ?? "") + " · " + byteText(writer.resultSize))
            if receipt == .complete || receipt == .externalData || receipt == .missingShaders {
                ShareLink(item: file) { Label("Сохранить или открыть в…", systemImage: "square.and.arrow.up") }
                    .buttonStyle(.borderedProminent)
            }
            ForEach(Array(writer.resultNotes.enumerated()), id: \.offset) { entry in
                Text(ForgeRussian.display(entry.element)).font(.footnote).foregroundStyle(.secondary)
            }
        }.task(id: file) {
            let expected = game.id
            let classic = classicTarget
            receipt = await Task.detached(priority: .userInitiated) {
                let info = IPAManifest.read(file)
                if let classic, info?["engine"] != "classic-vk" || info?["minimum_os"] != classic.rawValue {
                    return ForgeRules.Receipt.mismatch
                }
                return ForgeRules.inspect(info, expected: expected)
            }.value
        }
    }
}
