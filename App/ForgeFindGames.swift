import SwiftUI
import UniformTypeIdentifiers

struct ForgeFindGames: View {
    let titleID: String?
    var launcher: String? = nil
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var shelf: Shelf
    @EnvironmentObject private var queue: BuildQueue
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
    @State private var resources: ForgePort.ResourceScope = .package
    @State private var ports = Set<String>()
    @State private var loose = ForgePort.Inventory()
    @State private var packedFile: String?
    @State private var selection: String?
    @State private var preview: ForgePort.Inventory?
    @State private var previewError: String?
    @State private var revision = UUID()

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                List {
                    Section {
                        Button { revision = UUID() } label: {
                            Label("Обновить список", systemImage: "arrow.clockwise")
                        }.disabled(busy)
                        if folder != Engine.gamesDir {
                            Button("Вернуться в games") {
                                folder = Engine.gamesDir
                                resources = .package
                                query = ""
                                revision = UUID()
                            }.disabled(busy)
                        }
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
                        } else if ports.isEmpty {
                            Text("NRO не найден. Если это порт, нужен исполняемый файл игры. Одного ярлыка NSP недостаточно.").foregroundStyle(.orange)
                            if let packedFile {
                                Text("Распакуй архив в games · " + packedFile).font(.footnote)
                            }
                        }
                        if !busy && loose.count > 0 {
                            Text("Отдельные файлы во всей папке · " + loose.summary).font(.footnote)
                            if let largest = loose.largest {
                                Text("Самый большой · " + largest).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text("Папка · \(folder.lastPathComponent)")
                    } footer: {
                        Text("Поиск охватывает NRO, сжатые порты, ExeFS, NSP, NSZ, XCI и NUP. Для ZIP и 7z сначала распакуй архив.")
                    }
                    if !paths.isEmpty || !matches.isEmpty {
                        if let selection { review(selection) }
                        if !matches.isEmpty { rows("Подходящие NRO", matches) }
                        rows(matches.isEmpty ? "NRO" : "Другие NRO", paths.filter { ports.contains($0) })
                        let images = paths.filter { !ports.contains($0) }
                        if !images.isEmpty {
                            if ports.isEmpty {
                                rows("Образы и ExeFS", images)
                            } else {
                                DisclosureGroup("Другие файлы · " + String(images.count)) {
                                    ForEach(images.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }, id: \.self) { path in
                                        Button(path) { add(path) }.disabled(busy || chain.running || IPAExport.isExporting)
                                    }
                                }
                            }
                        }
                    }
                }
                .onChange(of: selection) { old, current in
                    if let current, current != old {
                        withAnimation { scroll.scrollTo("port-review", anchor: .top) }
                    }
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
                resources = selected.standardizedFileURL.path == Engine.gamesDir.standardizedFileURL.path ? .package : .matched
                query = ""
                revision = UUID()
            case .failure(let error): issue = error.localizedDescription
            }
        }
        .task(id: revision) { await scan() }
    }

    private func review(_ path: String) -> some View {
        Section {
            Text(path).font(.subheadline.bold()).textSelection(.enabled).id("port-review")
            DisclosureGroup("Откуда брать файлы · " + resources.rawValue) {
                Picker("Ресурсы NRO", selection: $resources) {
                    ForEach(ForgePort.ResourceScope.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }.disabled(busy)
                switch resources {
                case .package: Text("Берём папку игры вместе с switch и соседними данными.")
                case .tree: Text("Все ветки выбранной папки. Проверь, нет ли посторонних файлов.")
                case .nearby: Text("Папка самого NRO и её подпапки.")
                case .matched: Text("Только типовые ресурсы рядом с NRO.")
                }
            }
            if let preview {
                Text("Данные игры · " + preview.summary).font(.headline)
                if let largest = preview.largest {
                    Text("Крупнейший файл · " + largest).font(.footnote).textSelection(.enabled)
                } else {
                    Text("Внешних данных нет. Если они лежат в другой ветке, выбери «Вся папка».").foregroundStyle(.orange)
                }
                Button { add(path, build: true) } label: {
                    Label("Собрать игру", systemImage: "hammer.fill")
                        .frame(maxWidth: .infinity, minHeight: 34)
                }.buttonStyle(.borderedProminent)
                    .disabled(busy || chain.running || IPAExport.isExporting || !DeviceCompat.canRun)
                Button("Только добавить для настройки") { add(path) }
                    .disabled(busy || chain.running || IPAExport.isExporting)
            } else if let previewError {
                Text(previewError).foregroundStyle(.orange)
            } else {
                ProgressView("Проверка ресурсов…")
            }
        } header: {
            Text("Выбранный порт")
        } footer: {
            Text("Встроенные данные добавятся автоматически. После сборки нажми «Экспорт IPA».")
        }
        .task(id: resources.rawValue + "/" + path) {
            preview = nil
            previewError = nil
            do {
                let result = try await ForgePort.worker.preview(folder, target: Engine.gamesDir, selected: path, resources: resources)
                guard !Task.isCancelled, selection == path else { return }
                preview = result
            } catch {
                if !Task.isCancelled && selection == path { previewError = error.localizedDescription }
            }
        }
    }

    @ViewBuilder private func rows(_ heading: String, _ files: [String]) -> some View {
        let shown = files.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
        if !shown.isEmpty {
            Section(heading) {
                ForEach(shown, id: \.self) { path in
                    Button {
                        if ports.contains(path) {
                            if selection != path {
                                preview = nil
                                previewError = nil
                                selection = path
                            }
                            issue = nil
                        } else {
                            add(path)
                        }
                    } label: {
                        Label(path, systemImage: ports.contains(path) ? (selection == path ? "checkmark.circle.fill" : "gamecontroller") : "shippingbox")
                            .multilineTextAlignment(.leading)
                    }
                    .disabled(busy || chain.running || IPAExport.isExporting)
                }
            }
        }
    }

    @MainActor private func scan() async {
        busy = true
        selection = nil
        preview = nil
        ports = []
        packedFile = nil
        loose = ForgePort.Inventory()
        paths = []
        matches = []
        issue = nil
        hint = nil
        let root = folder, target = Engine.gamesDir, docs = Engine.documents
        let id = titleID?.uppercased()
        let work = Task.detached(priority: .userInitiated) { () async throws -> (ForgePort.Index, String?) in
            var suggested: String?
            if let id, id.count == 16, id.allSatisfy({ $0.isHexDigit }) {
                let url = docs.appendingPathComponent(".nxforge-\(id).nro-path")
                if let file = try? ForgePort.Part(url), file.length <= 4096,
                   let bytes = try? file.read(0, file.length) {
                    suggested = String(data: bytes, encoding: .utf8)
                }
            }
            if root == target { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true) }
            let found = try await ForgePort.worker.discover(root, target: target)
            return (found, suggested ?? found.hint)
        }
        do {
            let (found, suggested) = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled else { return }
            hint = suggested
            let local = root.standardizedFileURL.path == target.standardizedFileURL.path
            if local { library.forgeUpdateImages(found.nestedImages) }
            loose = found.loose
            packedFile = found.packedFile
            ports = Set(found.portPaths)
            matches = found.suggestedPorts(hint: hint, launcher: local ? launcher : nil)
            let preferred = Set(matches)
            paths = found.paths.filter { !preferred.contains($0) }.sorted()
            if matches.count == 1 { selection = matches.first }
            else if ports.count == 1 { selection = ports.first }
        } catch {
            guard !Task.isCancelled else { return }
            issue = error.localizedDescription
        }
        busy = false
    }

    @MainActor private func add(_ path: String, build: Bool = false) {
        guard !busy, !chain.running, !IPAExport.isExporting else { return }
        busy = true
        importing = true
        issue = nil
        let root = folder, target = Engine.gamesDir, mode = resources
        Task { @MainActor in
            defer { busy = false; importing = false }
            do {
                let result = try await ForgePort.worker.prepare(root, target: target, selected: path, search: true, resources: mode)
                guard let result else { throw ForgePort.Problem("Файл больше не доступен. Повтори поиск.") }
                let nested = result.archive.deletingLastPathComponent().standardizedFileURL.path != target.standardizedFileURL.path
                if nested && ForgePort.isInsideGames(result.archive, target: target) &&
                    !library.forgeNestedImages.contains(where: { $0.path == result.archive.path }) {
                    library.forgeNestedImages.append(result.archive)
                }
                library.registerPicked(result.archive)
                GamesFolder.shared.scan()
                shelf.notice = nested ? "Открыто из games без копирования · " + path
                    : "Добавлено · " + path + "\n" + result.summary
                if build, let id = result.portID, !chain.running, !IPAExport.isExporting {
                    // Use this exact file even when the shelf still lists a forwarder
                    // or a previous package with the same title ID.
                    let name = result.archive.deletingPathExtension().lastPathComponent
                    let size = try result.archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    let entry = ImportEntry(id: result.archive.path, name: name, size: Int64(size),
                                            kind: "NUP", titleId: id, icon: nil, meta: nil)
                    let item = ShelfItem(id: "f:" + entry.id, name: name, titleId: id, kind: "NUP",
                                         size: entry.size, icon: nil, state: .notBuilt, importEntry: entry)
                    shelf.requestedTab = "Build"
                    shelf.build(item, library: library, chain: chain, queue: queue)
                }
                dismiss()
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

extension LibraryStore {
    func forgeUpdateImages(_ images: [URL]) {
        guard forgeNestedImages != images else { return }
        forgeNestedImages = images
        refresh()
    }
}

extension ShelfItem {
    var forgePossibleLauncher: Bool {
        kind.uppercased() == "NSP" && (name.localizedCaseInsensitiveContains("forwarder") || (size > 0 && size < 1024 * 1024))
    }

    @MainActor var forgeLauncherPath: String? {
        guard let path = importEntry?.id else { return nil }
        let base = Engine.gamesDir.standardizedFileURL.pathComponents
        let file = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard file.count > base.count, file.starts(with: base) else { return nil }
        return file.dropFirst(base.count).joined(separator: "/")
    }
}

// A port isn't a playable game until its NUP has been prepared and built.
// Keep loose files visible in Games without creating fake library entries.
struct ForgeLibraryPorts: View {
    let revision: UUID
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var chain: ChainRunner
    @Environment(\.scenePhase) private var phase
    @State private var details = "Идёт поиск в games…"
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "folder.badge.magnifyingglass").font(.title2)
                VStack(alignment: .leading, spacing: 4) {
                    Text("NRO и ресурсы").font(.headline)
                    Text(details).font(.footnote).foregroundStyle(.secondary)
                }.multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.right").font(.footnote)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .disabled(chain.running || IPAExport.isExporting)
        .sheet(isPresented: $open) { ForgeFindGames(titleID: nil) }
        .task(id: phase == .active && !chain.running && !open ? revision : nil) {
            guard phase == .active, !chain.running, !open else { return }
            let root = Engine.gamesDir
            do {
                let found = try await ForgePort.worker.discover(root, target: root)
                guard !Task.isCancelled else { return }
                library.forgeUpdateImages(found.nestedImages)
                let count = found.ports.count
                let label = count == 0 ? "NRO не найден" : "NRO · " + String(count)
                details = label + "   /   " + found.loose.summary
            } catch {
                if !Task.isCancelled { details = error.localizedDescription }
            }
        }
    }
}

struct ForgeLauncherButton: View {
    let item: ShelfItem
    @EnvironmentObject private var chain: ChainRunner
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            Label("Найти NRO", systemImage: "folder.badge.magnifyingglass")
                .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(.bordered)
        .disabled(chain.running || IPAExport.isExporting)
        .sheet(isPresented: $open) {
            ForgeFindGames(titleID: item.game?.id ?? item.titleId, launcher: item.forgeLauncherPath)
        }
    }
}
