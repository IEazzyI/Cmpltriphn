import SwiftUI

enum ForgeAccess {
    static var embeddedFolder: URL? {
        guard let id = ExportedGame.manifest?["title_id"] else { return nil }
        return ExportedGame.root.appendingPathComponent("documents/games/" + id)
    }
    static let rules = embeddedFolder.flatMap { ForgePolicy.read($0) }
    static var restricted: Bool { rules != nil }
    static var lockedMenuTitles: [String] { rules?.lockedMenuTitles() ?? [] }
    static func allows(_ key: String) -> Bool { rules?.allows(key) ?? true }
    static var hasSettings: Bool { !restricted || rules?.editable.isEmpty == false }

    static func restore(_ id: String, fresh: Bool) throws {
        guard let rules, let folder = embeddedFolder else { return }
        let dir = Engine.gameDir(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func read(_ file: URL) throws -> String {
            guard FileManager.default.fileExists(atPath: file.path) else { return "" }
            return try String(contentsOf: file, encoding: .utf8)
        }
        let dest = dir.appendingPathComponent("settings.tsv")
        let original = try read(folder.appendingPathComponent("settings.tsv"))
        let old = try read(dest)
        let next = rules.merged(author: original, player: old)
        if next != old { try next.write(to: dest, atomically: true, encoding: .utf8) }
        if !allows("shader_gl_capture") {
            AppSettings.set(ExportedGame.glCaptureKey, bool: ExportedGame.manifest?["gl_capture"] == "on")
        }
        if fresh || !allows("layout") {
            for file in ["forge_buttons.json", "touch_layout.json"] {
                let from = folder.appendingPathComponent(file), to = dir.appendingPathComponent(file)
                if FileManager.default.fileExists(atPath: from.path) {
                    try Data(contentsOf: from).write(to: to, options: .atomic)
                } else if FileManager.default.fileExists(atPath: to.path) {
                    try FileManager.default.removeItem(at: to)
                }
            }
            UserDefaults.standard.removeObject(forKey: ForgeButtons.profile(id))
        }
    }
}

struct ForgePermissions: View {
    let id: String
    @State private var show = false
    @State private var allowed = Set<String>()
    @State private var problem: String?
    @State private var query = ""
    private var dir: URL { Engine.gameDir(id) }
    private typealias Option = (key: String, title: LocalizedStringKey)
    private static let options: [Option] = [
        ("layout", "Раскладка экранных кнопок"),
        ("ui_language", "Язык приложения"),
        ("shader_gl_capture", "Сохранение шейдеров OpenGL"),
        (GameLanguageLogic.key, "Langue du jeu"),
        ("DM_RUMBLE", "Vibrations du jeu"),
        ("DM_RUMBLE_GAIN", "Force des vibrations"),
        ("DM_RUMBLE_MIN", "Seuil des vibrations"),
        ("DM_TOUCH_HAPTICS", "Retour tactile"),
        ("DM_PAD_PRESS_TO_JOIN", "Appuyer pour rejoindre"),
        ("DM_PAD_LETTERS", "Boutons par lettre"),
        ("pad_back", "Boutons arrière GL / GR"),
        ("DM_MENU_BUTTON", "Bouton menu en jeu"),
        ("auto_tune", "Mode Auto"),
        ("fps", "Images par seconde"),
        ("DM_VARIABLE_STEP", "Cadence variable"),
        ("upscaler", "Upscaling MetalFX"),
        ("mode", "Mode de la console"),
        ("DM_DISPLAY_RES", "Résolution TV"),
        (GameHDRLogic.key, "HDR"),
        ("picture", "Cadrage de l'image"),
        ("DM_SCREEN_ASPECT", "Forme de l'image"),
        ("show_fps", "Afficher les images par seconde"),
        ("phone_haptics", "Vibrations (Haptics)"),
        ("lan_play", "Multijoueur local"),
        ("render_scale", "Taille de la 3D"),
        ("gfx_scale", "Échelle graphique Switch 2"),
        ("mip_skip", "Textures réduites"),
        ("lod_bias", "Détail des textures (LOD)"),
        ("aniso", "Filtrage anisotrope"),
        ("present_aa", "Lissage des bords (FXAA)"),
        ("present_color", "Couleurs"),
        ("present_filter", "Filtre 2D"),
        ("present_sharp", "Netteté (RCAS)"),
        ("ue_tex_pool", "Pool textures Unreal Engine"),
        ("ue_view_distance", "Distance d'affichage (Unreal)"),
        ("ue_lod_bias", "Textures distantes (Unreal)"),
        ("prewarm", "Préparation pendant la partie"),
        ("shader_prefetch", "Pré-chargement des shaders"),
        ("pso_head", "Pré-compilation au lancement"),
        ("pso_nowait", "Compilation sans blocage"),
        ("low_memory", "Mode mémoire GPU basse (anti-Jetsam)"),
        ("pso_warm_max", "Limite de préchauffage des pipelines"),
        ("fps_payback", "Rattrapage de cadence (Payback)"),
        ("low_latency", "Présentation & latence"),
        ("thermal_cap", "Bridage thermique 30 FPS"),
        ("res_trickle", "Lissage de résolution"),
        ("framegen", "Frame generation"),
        ("pso_mtl4", "Pipelines Metal 4 (expérimental)"),
        ("memless", "Mémoire GPU économisée (expérimental)"),
        ("coolboost", "CoolBoost & cœurs éco"),
        ("skip_retired", "Ignorer textures libérées (expérimental)"),
        ("skip_shadows", "Ombres dynamiques (expérimental)"),
        ("no_trilinear", "Filtrage bilinéaire (sans trilinéaire)"),
        ("aniso_cap", "Plafond d'anisotropie (expérimental)"),
        ("skip_tess", "Ignorer la tessellation (expérimental)"),
        ("skip_geo", "Ignorer les geometry shaders (expérimental)"),
        ("skip_bloom", "Couper le Bloom / Glow HDR (expérimental)"),
        ("skip_cubemap", "Ignorer les réflexions cubemap (expérimental)"),
        ("fps_hold", "Maintien de cadence (FPS Hold)"),
        ("mfx_temporal", "MetalFX temporel (expérimental)"),
        ("mfx_interp", "Interpolation MetalFX (expérimental)"),
        ("pass_trim", "Passes de rendu inutiles (expérimental)"),
        ("tex_lossy", "Textures compressées avec perte (expérimental)"),
        ("tex_adaptive", "Textures adaptatives (expérimental)"),
        ("lod_bias_auto", "Textures nettes en échelle réduite"),
        ("present_dither", "Dithering anti-banding (SDR)"),
        ("audio_mute", "Couper le son du jeu"),
        ("virtual_nmouse", "Souris virtuelle Switch 2"),
        ("no_bc_astc", "Compression GPU BC → ASTC"),
        ("mem_purge_mb", "Purge mémoire avant lancement"),
    ]
    private static var all: Set<String> { Set(options.map { $0.key }) }
    private func reload() { allowed = ForgePolicy.read(dir)?.editable.intersection(Self.all) ?? Self.all }

    var body: some View {
        Button {
            reload()
            query = ""
            show = true
        } label: {
            Label("Что можно менять в IPA", systemImage: "lock.open")
            Spacer()
            Text(allowed == Self.all ? "Всё" : "\(allowed.count) из \(Self.all.count)")
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.bordered)
        .onAppear { reload() }
        .sheet(isPresented: $show, onDismiss: reload) {
            NavigationStack {
                List {
                    Section {
                        Button("Разрешить всё") { allowed = Self.all }
                        Button("Запретить всё") { allowed.removeAll() }
                    } footer: {
                        Text("Включи то, что игрок сможет менять. В обоих игровых меню закрытые параметры и смена профиля будут неактивны. Некоторые пункты зависят от игры и устройства.")
                    }
                    Section("Разрешено · \(allowed.count) из \(Self.all.count)") {
                        ForEach(Self.options.indices, id: \.self) { index in
                            let item = Self.options[index]
                            if query.isEmpty || item.key.localizedCaseInsensitiveContains(query) ||
                                item.title.searchTexts.contains(where: { $0.localizedCaseInsensitiveContains(query) }) {
                                Toggle(item.title, isOn: Binding(get: { allowed.contains(item.key) }, set: { on in
                                    if on { allowed.insert(item.key) } else { allowed.remove(item.key) }
                                }))
                            }
                        }
                    }
                }
                .searchable(text: $query)
                .navigationTitle("Права в IPA")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Отмена") { show = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Сохранить") {
                            do {
                                try ForgePolicy.write(allowed == Self.all ? nil : ForgePolicy(editable: allowed), to: dir)
                                show = false
                            } catch { problem = error.localizedDescription }
                        }
                    }
                }
                .alert("Не удалось сохранить", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                    Button("OK") { problem = nil }
                } message: { Text(problem ?? "") }
            }
        }
    }
}

struct ForgeLayoutLink: View {
    let id: String
    @State private var editing = false
    var body: some View {
        Button { editing = true } label: {
            Label("Раскладка экранных кнопок", systemImage: "gamecontroller")
        }
        .buttonStyle(.bordered)
        .fullScreenCover(isPresented: $editing) { TouchLayoutEditor(name: id, titleId: id) }
    }
}

struct ForgePrebuild: View {
    let id: String
    @State private var open = false
    @State private var tick = 0
    var body: some View {
        Button { open = true } label: {
            Label("Настройки игры и права в IPA", systemImage: "slider.horizontal.3")
        }
        .buttonStyle(.bordered)
        .sheet(isPresented: $open) {
            NavigationStack {
                ScrollView { GameSettingsCard(id: id, refresh: $tick).padding() }
                    .navigationTitle("До компиляции")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Готово") { open = false } }
                    }
            }.preferredColorScheme(.dark)
        }
    }
}
