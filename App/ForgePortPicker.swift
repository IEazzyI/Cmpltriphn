import SwiftUI

struct ForgePortPicker: View {
    let selection: ForgePort.Selection
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(selection.paths.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }, id: \.self) { path in
                        Button {
                            choose(path)
                            dismiss()
                        } label: {
                            Label(path, systemImage: "gamecontroller")
                                .multilineTextAlignment(.leading)
                        }
                    }
                } header: {
                    Text(selection.folder.lastPathComponent)
                } footer: {
                    Text("Выбери файл для запуска. Общие ресурсы из его папки попадут в сборку.")
                }
            }
            .navigationTitle("Выбери игру")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Имя файла или папка")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
            }
        }
    }
}

/// Keep one queue per presentation host. Files can send several URLs while
/// the previous folder is still being scanned or waiting for a choice.
@MainActor
final class ForgeImports: ObservableObject {
    @Published var selection: ForgePort.Selection?
    var chosen: String?
    private var pending = [URL]()
    private var busy = false

    func add(_ url: URL, library: LibraryStore, shelf: Shelf) {
        if !url.hasDirectoryPath && !ForgePort.isPort(url) &&
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
            library.registerPicked(url)
            GamesFolder.shared.scan()
            return
        }
        pending.append(url)
        next(library, shelf)
    }

    // Preserve the ordinary folder's base/update/DLC selection.
    func folder(_ url: URL, library: LibraryStore, shelf: Shelf,
                ordinary: @escaping () -> Void) {
        Task {
            guard let found = try? await ForgePort.worker.discover(url, target: Engine.gamesDir),
                  !found.ports.isEmpty || !found.mains.isEmpty else {
                ordinary()
                return
            }
            pending.append(url)
            next(library, shelf)
        }
    }

    func resume(_ library: LibraryStore, _ shelf: Shelf) {
        let path = chosen
        chosen = nil
        if path == nil && !pending.isEmpty { pending.removeFirst() }
        next(library, shelf, selected: path)
    }

    private func next(_ library: LibraryStore, _ shelf: Shelf, selected: String? = nil) {
        guard !busy, selection == nil, let url = pending.first else { return }
        busy = true
        shelf.notice = "Проверка игры и подготовка ресурсов…"
        Task {
            do {
                let prepared = try await ForgePort.worker.prepare(url, target: Engine.gamesDir,
                                                                  selected: selected, search: true)
                if let prepared {
                    library.registerPicked(prepared.archive)
                    GamesFolder.shared.scan()
                    shelf.notice = prepared.summary
                } else {
                    shelf.notice = "В папке нет игры. Выбери NRO или образ игры."
                }
            } catch let request as ForgePort.Selection {
                shelf.notice = nil
                busy = false
                selection = request
                return
            } catch {
                shelf.notice = "Не удалось добавить игру. " + error.localizedDescription
            }
            pending.removeFirst()
            busy = false
            next(library, shelf)
        }
    }
}
