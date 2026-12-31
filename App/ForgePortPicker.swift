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
