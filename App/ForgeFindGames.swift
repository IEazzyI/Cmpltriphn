import SwiftUI
import UniformTypeIdentifiers

struct ForgeFindGames: View {
    let titleID: String?
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var shelf: Shelf
    @EnvironmentObject private var chain: ChainRunner
    @State private var folder = Engine.gamesDir
    @State private var picking = false
    @State private var query = ""
    @State private var paths = [String]()
    @State private var matches = [String]()
    @State private var hint: String?
    @State private var issue: String?
    @State private var busy = false
    @State private var importing = false
    @State private var allResources = false
    @State private var revision = UUID()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { picking = true } label: {
                        Label("Выбрать папку", systemImage: "folder.badge.magnifyingglass")
                    }
                    .disabled(busy)
                    if let hint {
                        Text("Ярлык ищет \(hint)").font(.footnote).textSelection(.enabled)
                    }
                    if busy {
                        ProgressView(importing ? "Добавление игры…" : "Поиск во вложенных папках…")
                    } else if let issue {
                        Text(issue).foregroundStyle(.orange)
                    } else if paths.isEmpty && matches.isEmpty {
                        Text("Игр не найдено. Выбери папку, куда распаковал игру.")
                    }
                } header: {
                    Text("Папка · \(folder.lastPathComponent)")
                } footer: {
                    Text("Поиск охватывает NRO, сжатые порты, ExeFS, NSP, NSZ, XCI и NUP. Для ZIP и 7z сначала распакуй архив.")
                }
                if !paths.isEmpty || !matches.isEmpty {
                    Section {
                        Toggle("Все соседние файлы NRO", isOn: $allResources)
                    } footer: {
                        Text(allResources
                             ? "Включай только в отдельной папке игры. В пакет попадут и посторонние файлы из неё."
                             : "Для NRO автоматически добавятся типовые ресурсы и папка с именем игры. Выбранный образ из другой папки скопируется в games.")
                    }
                    if !matches.isEmpty { rows("Совпадения с ярлыком", matches) }
                    rows((matches.isEmpty ? "Найдено · " : "Другие файлы · ") + String(paths.count), paths)
                }
            }
            .navigationTitle("Поиск игр")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Имя, папка или расширение")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }.disabled(importing)
                }
            }
        }
        .interactiveDismissDisabled(importing)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let selected):
                folder = selected
                allResources = false
                query = ""
                revision = UUID()
            case .failure(let error): issue = error.localizedDescription
            }
        }
        .task(id: revision) { await scan() }
    }

    @ViewBuilder private func rows(_ heading: String, _ files: [String]) -> some View {
        let shown = files.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
        if !shown.isEmpty {
            Section(heading) {
                ForEach(shown, id: \.self) { path in
                    Button { add(path) } label: {
                        Label(path, systemImage: "plus.circle").multilineTextAlignment(.leading)
                    }
                    .disabled(busy || chain.running || IPAExport.isExporting)
                }
            }
        }
    }

    @MainActor private func scan() async {
        busy = true
        paths = []
        matches = []
        issue = nil
        hint = nil
        let root = folder, target = Engine.gamesDir, docs = Engine.documents
        let id = titleID?.uppercased()
        let work = Task.detached(priority: .userInitiated) { () throws -> ([String], String?) in
            var suggested: String?
            if let id, id.count == 16, id.allSatisfy({ $0.isHexDigit }) {
                let url = docs.appendingPathComponent(".nxforge-\(id).nro-path")
                if let file = try? ForgePort.Part(url), file.length <= 4096,
                   let bytes = try? file.read(0, file.length) {
                    suggested = String(data: bytes, encoding: .utf8)
                }
            }
            if root == target { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true) }
            let found = try ForgePort.discover(root, target: target)
            return (found.ports.map { $0.path.joined(separator: "/") }.sorted() +
                    (found.mains + found.images).map { $0.path.joined(separator: "/") }.sorted(), suggested ?? found.hint)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled else { return }
            hint = result.1
            matches = ForgePort.matches(result.0, hint: hint)
            let preferred = Set(matches)
            paths = result.0.filter { !preferred.contains($0) }
        } catch {
            guard !Task.isCancelled else { return }
            issue = error.localizedDescription
        }
        busy = false
    }

    @MainActor private func add(_ path: String) {
        guard !busy, !chain.running, !IPAExport.isExporting else { return }
        busy = true
        importing = true
        issue = nil
        let root = folder, target = Engine.gamesDir, includeAll = allResources
        Task { @MainActor in
            defer { busy = false; importing = false }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try ForgePort.prepare(root, target: target, selected: path, search: true, allResources: includeAll)
                }.value
                guard let result else { throw ForgePort.Problem("Файл больше не доступен. Повтори поиск.") }
                library.registerPicked(result.archive)
                GamesFolder.shared.scan()
                library.refresh()
                shelf.notice = "Добавлено · " + path + "\n" + result.summary
                dismiss()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}
