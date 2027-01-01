"""Apply the NXForgeGG UI to a clean, pinned iBuilderNX checkout before XcodeGen."""
import json
import plistlib
import re
import shutil
import sys
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ID = "com.ieazzyi.nxforge"
VERSION = "0.16.0"


def replace_once(path, old, new):
    text = path.read_text()
    if text.count(old) != 1:
        raise RuntimeError(f"Source drift in {path}: expected one {old[:65]!r}")
    path.write_text(text.replace(old, new))


def port_native(base):
    crates = base/"crates"
    for target, module in (("ffi", "forge_image"), ("rewrite", "forge_start"), ("shadersplit", "forge_dksh")):
        path = crates/("ibuilder-" + target)/"src"
        shutil.copyfile(ROOT/"Build"/(module+".rs"), path/(module+".rs"))
        with (path/"lib.rs").open("a") as f:
            f.write("\nmod " + module + ";\n")

    # Use the same cancellable progress callback as the NCA export path.
    export = crates/"ibuilder-ffi/src/export.rs"
    src = export.read_text()
    a = src.index("        let sc = match romfs_nca::read_sidecar(&sidecar)", src.index('fn ibuilder_export_full_image('))
    b = src.index("        let say_line =", a)
    end = src.index("        let say_ref:", b)
    replace_once(export, src[a:end], src[b:end] + """        let mut magic = [0u8; 8];
        if std::fs::File::open(&sidecar).and_then(|mut f| std::io::Read::read_exact(&mut f, &mut magic)).is_ok()
            && &magic == ibuilder_nup::romfs_src::SRC_MAGIC {
            return match crate::forge_image::materialize(&docs, &sidecar, Path::new(&image), &CANCEL, &progress_fn) {
                Ok(n) => { say_line(&format!("NUP → RomFS · {n} байт")); 0 }
                Err(reason) => fail(reason),
            };
        }
""" + src[a:b])
    rewrite = crates/"ibuilder-rewrite/src/rewriter.rs"
    replace_once(rewrite, "    let bss = module.bss as i64;", """    let libnx = crate::forge_start::detect(name, file, &module.image)?;
    let bss = module.bss as i64 + if libnx { 16 } else { 0 };""")
    replace_once(rewrite, "    rw.run()?;\n    rw.finish()", """    rw.run()?;
    if libnx { crate::forge_start::link(&mut rw)?; }
    rw.finish()""")
    pipeline = crates/"ibuilder-pipeline/src/rewrite.rs"
    replace_once(pipeline, "    h.update(version.as_bytes());", r"""    h.update(version.as_bytes());
    if src.file_name().and_then(|s| s.to_str()) == Some("main") {
        let mut hdr = [0u8; 20];
        if fs::File::open(src)?.read_exact(&mut hdr).is_ok() && &hdr[16..] == b"NRO0" {
            h.update(b"\0forge-libnx-v1");
        }
    }""")
    split = crates/"ibuilder-shadersplit/src"
    replace_once(split/"scan.rs", '    if ext.eq_ignore_ascii_case(".glslcobj") {', '''    if ext.eq_ignore_ascii_case(".dksh") {
        let src = f.loc.open().map_err(ioerr)?;
        if src.len() <= 16 * 1024 * 1024 {
            let raw = src.read_all().map_err(ioerr)?;
            if let Some(found) = crate::forge_dksh::decode(&raw, rel) {
                return finish(cx, rel, found, [], Trees::new());
            }
        }
        return Ok(FileResult::empty(rel));
    }
    if ext.eq_ignore_ascii_case(".glslcobj") {''')
    record = split/"record.rs"
    replace_once(record, '    // Monster Boy .glslcobj', '''    Reader {
        name: "dksh",
        rev: 1,
        claims: &[".dksh"],
        tags: &[],
    },
    // Monster Boy .glslcobj''')
    replace_once(record, '    } else if lower.ends_with(".glslcobj") {', '''    } else if lower.ends_with(".dksh") {
        out.push("dksh");
    } else if lower.ends_with(".glslcobj") {''')
    replace_once(record, "diesel=1 drp=2", "diesel=1 dksh=1 drp=2")


def native(base):
    port_native(base)
    subprocess.run(["patch", "-p1", "-i", str(ROOT/"Build/nro.patch")], cwd=base, check=True)
    shutil.copyfile(ROOT/"Build/nro.rs", base/"crates/ibuilder-pipeline/src/nro.rs")
    profile = base/"crates/ibuilder-profile/src"
    replace_once(profile/"facts.rs", '''let mut magic = [0u8; 4];
        let ok = File::open(&p)?.read(&mut magic)? == 4 && &magic == b"NSO0";''', '''let mut magic = [0u8; 20];
        let n = File::open(&p)?.read(&mut magic)?;
        let ok = n >= 4 && &magic[..4] == b"NSO0" || n == 20 && &magic[16..20] == b"NRO0";''')
    replace_once(profile/"derive.rs", '(&head[..4] == b"NSO0").then', '(&head[..4] == b"NSO0" || &head[16..20] == b"NRO0").then')
    replace_once(profile/"nso.rs", '''            return fmt_err(format!(
                "{name}: NRO modules are not supported by this loader (profile derivation reads ExeFS NSOs only)"
            ));''', '''            if head.len() < 128 {
                return fmt_err(format!("{name}: truncated NRO header"));
            }
            let size = u32le(&head, 24) as usize;
            if size < 128 || size as u64 > len || size as u64 > ibuilder_nso::MAX_IMAGE_SIZE as u64 {
                return fmt_err(format!("{name}: invalid NRO image size"));
            }
            let mut bytes = vec![0; size];
            src.read_at(0, &mut bytes)?;
            let m = ibuilder_nso::load(&bytes, name).map_err(|e| Error::Format(e.0))?;
            return Ok(Module { image: m.image, segments: m.segments.map(|(o,n)| (u64::from(o),u64::from(n))), bss: m.bss, build_id: m.build_id });''')
    crate = base/"crates/ibuilder-nup"
    shutil.copyfile(ROOT/"Build/lz4b.rs", crate/"src/lz4b.rs")
    replace_once(crate/"Cargo.toml", "[dependencies]", "[dependencies]\nlz4_flex.workspace = true")
    lock = base/"Cargo.lock"
    ffi = base/"crates/ibuilder-ffi"
    shutil.copyfile(ROOT/"Build/port_decode.rs", ffi/"src/port_decode.rs")
    with (ffi/"src/lib.rs").open("a") as out:
        out.write("\nmod port_decode;\n")
    replace_once(ffi/"Cargo.toml", "[dependencies]", "[dependencies]\nlz4_flex.workspace = true")
    deps = lock.read_text().split('name = "ibuilder-ffi"\n',1)[1].split(']',1)[0]
    replace_once(lock, 'name = "ibuilder-ffi"\n'+deps,
                 'name = "ibuilder-ffi"\n'+deps.replace(' "libc",', ' "libc",\n "lz4_flex",'))
    entry = lock.read_text().split('name = "ibuilder-nup"\n',1)[1].split(']',1)[0]
    replace_once(lock, 'name = "ibuilder-nup"\n'+entry,
                 'name = "ibuilder-nup"\n'+entry.replace(' "libc",', ' "libc",\n "lz4_flex",'))
    replace_once(crate/"src/lib.rs", "mod nup;", "mod lz4b;\nmod nup;")
    shutil.copyfile(ROOT/"Build/nup_dlc.rs", crate/"src/nup_dlc.rs")
    replace_once(crate/"src/lib.rs", "mod nup;", "mod nup_dlc;\nmod nup;")
    replace_once(crate/"src/scan.rs",
        "        if !(k.title_id > aoc_base && k.title_id - aoc_base <= 2000) {",
        """        let decision = crate::nup_dlc::classify(application, aoc_base, k.title_id);
        if decision == crate::nup_dlc::Decision::OtherEdition {
            continue;
        }
        if decision == crate::nup_dlc::Decision::Reject {""")
    replace_once(crate/"src/extract.rs", "    let sc = scan(&n, program)?;",
        """    let sc = scan(&n, program)?;
    for package in &n.packages {
        if package.kind == crate::nup::ADDON &&
            crate::nup_dlc::classify(sc.application, sc.aoc_base, package.title_id)
                == crate::nup_dlc::Decision::OtherEdition {
            opts.say(&format!("nup: DLC {:016X} пропущено: другая версия игры (база {:016X})",
                              package.title_id, sc.application));
        }
    }""")
    reader = crate/"src/nup.rs"
    replace_once(reader, "(codec != 0 && codec != 1)", "codec > 2")
    replace_once(reader, "this reads raw and zstd", "expected raw, zstd or LZ4B")
    replace_once(reader, "0 raw, 1 zstd", "0 raw, 1 zstd, 2 LZ4B")
    replace_once(reader, "    /// file `i`'s first", """    fn decode_extent(&self, f: FileRec, src: &mut dyn std::io::Read,
        sink: &mut dyn FnMut(&[u8]) -> std::io::Result<()>) -> std::result::Result<(),String> {
        if f.codec == 2 {
            crate::lz4b::decode(src, f.size, f.esz, sink)
        } else {
            self.backend.decode_frame(src, sink)
        }
    }

    /// file `i`'s first""")
    for prefix in ("let r = ", "let _ = "):
        replace_once(reader, prefix+"self.backend.decode_frame(&mut src,", prefix+"self.decode_extent(f, &mut src,")

    shutil.copyfile(ROOT/"Build/unsigned.rs",base/"crates/ibuilder-export/src/unsigned.rs")
    subprocess.run(["patch", "-p1", "-i", str(ROOT/"Build/unsigned.patch")], cwd=base,check=True)
    shutil.copyfile(ROOT/"Build/shader_export.rs", base/"crates/ibuilder-export/src/shader_export.rs")
    subprocess.run(["patch", "-p1", "-i", str(ROOT/"Build/shader-export.patch")], cwd=base, check=True)
    # Keep games exported by a second installed compiler independent of NXForgeGG.
    replace_once(base/"crates/ibuilder-export/src/lib.rs",
                 'pub const BUNDLE_ID_PREFIX: &str = "dev.ibuildernx.game";',
                 f'pub const BUNDLE_ID_PREFIX: &str = "{ID}.game";')


    classic_export(base)


def classic_export(base):
    src = base/"crates/ibuilder-export/src"
    shutil.copyfile(ROOT/"Build/classic_export.rs", src/"classic.rs")
    lib = src/"lib.rs"
    replace_once(lib, "mod unsigned;", "mod unsigned;\nmod classic;")
    replace_once(lib, 'rel == "Info.plist"\n            || rel == "Assets.car"',
                 'rel == "Info.plist"\n            || rel.starts_with("Classic/")\n            || rel == "Assets.car"')
    replace_once(lib, '    Ok(Plan {', '    let mut result = Plan {')
    replace_once(lib, '        main_exe,\n    })', """        main_exe,
    };
    classic::prepare(req, &mut result)?;
    Ok(result)""")
    replace_once(lib, '    // what signs it, said in the manifest', """    classic::stage(req, &mut plan, &scratch.0, cancelled)?;
    // what signs it, said in the manifest""")


def strings(loc):
    translations = json.loads((ROOT/"App/Russian.json").read_text())
    for part in sorted((ROOT/"App").glob("Russian-*.json")):
        extra = json.loads(part.read_text())
        if extra.keys() & translations.keys():
            raise ValueError(f"Duplicate Russian keys in {part}")
        translations.update(extra)
    ru = loc/"ru.lproj"
    ru.mkdir(exist_ok=True)
    # Start with complete tables so secondary controls never fall back to raw keys.
    for item in loc.glob("*.lproj/InfoPlist.strings"):
        item.write_text(item.read_text().replace("iBuilderNX", "NXForgeGG"))
    en = loc/"en.lproj"
    seen = set()
    def translated(m):
        key, raw = m.groups()
        if key in translations:
            new = translations[key]
            if re.findall(r"%(?:[0-9]+\$)?(?:lld|ld|d|@|u|f|s|%)", key) != re.findall(r"%(?:[0-9]+\$)?(?:lld|ld|d|@|u|f|s|%)", new):
                raise ValueError(f"Format specifiers changed for {key}")
            seen.add(key)
            return f'"{key}" = {json.dumps(new, ensure_ascii=False)};'
        raise ValueError(f"Missing Russian translation: {key}")
    original = (en/"Localizable.strings").read_text()
    result = re.sub(r'^"((?:[^"\\]|\\.)*)" = "(.*)";$', translated, original, flags=re.M)
    if set(translations) != seen:
        raise ValueError(f"Unknown localization keys: {set(translations) - seen}")
    (ru/"Localizable.strings").write_text(result)
    (ru/"InfoPlist.strings").write_text(
        '"CFBundleDisplayName" = "NXForgeGG";\n"CFBundleName" = "NXForgeGG";\n'
        '"NSLocalNetworkUsageDescription" = "Локальная сеть нужна для игры по Wi-Fi и подключения к выбранному хранилищу.";\n'
        '"NSPhotoLibraryAddUsageDescription" = "NXForgeGG сохраняет снимки экрана и записи игр в Фото.";\n')
    (ru/"AppShortcuts.strings").write_text(
        '"Optimiser le stockage dans ${applicationName}" = "Освободить место в ${applicationName}";\n'
        '"Préparer les shaders dans ${applicationName}" = "Подготовить шейдеры в ${applicationName}";\n'
        '"Vérifier l\'export IPA dans ${applicationName}" = "Проверить экспорт IPA в ${applicationName}";\n')
    # Change only displayed values, never the lookup keys or identifiers used by the engine.
    for table in loc.glob("*.lproj/*.strings"):
        if table.parent == ru:
            continue
        def display(m):
            value = m[2].replace("ibuilder_create", "NXForgeGG").replace("dev.ibuildernx.game", ID+".game")
            value = re.sub(r"(?i)\biBuilder(?:NX)?\b", "NXForgeGG", value)
            value = re.sub(r"(?i)\b(?:seedds/)?(?:nxnative|nx2apple|hc-nv2msl)\b", "Classic", value)
            return m[1]+value+'";'
        table.write_text(re.sub(r'^("(?:[^"\\]|\\.)*"\s*=\s*")(.*)";$', display, table.read_text(), flags=re.M))
    print(f"Russian overrides: {len(seen)}")


def ui(base):
    subprocess.run(["patch", "-p1", "-i", str(ROOT/"Build/reactor.patch")], cwd=base,check=True)
    for patch in ("buttons", "permissions", "shader-player"):
        subprocess.run(["patch", "-p1", "-i", str(ROOT/f"Build/{patch}.patch")], cwd=base, check=True)
    project = base/"ios-app/project.yml"
    app = base/"ios-app/HyperCore"
    shutil.copyfile(ROOT/"App/ForgeControls.m", app/"App/ForgeControls.m")
    with (app/"Support/Bridging-Header.h").open("a") as header:
        header.write("""
#import <UIKit/UIKit.h>
#include <stdint.h>
int32_t forge_decode_port(uint32_t, int32_t, int32_t, uint64_t, uint64_t);
UIMenu * _Nullable ForgeGameMenu(NSArray<NSString *> * _Nonnull lockedTitles);
BOOL ForgeInstallControls(void * _Nonnull pad, NSString * _Nullable gameID, NSString * _Nullable path,
                          NSArray<NSString *> * _Nonnull lockedTitles, BOOL layoutAllowed);
""")
    replace_once(project, "PRODUCT_BUNDLE_IDENTIFIER: dev.ibuilder.app", "PRODUCT_BUNDLE_IDENTIFIER: "+ID)
    replace_once(project, 'MARKETING_VERSION: "0.2.6"', f'MARKETING_VERSION: "{VERSION}"')
    replace_once(project, 'iOS: "17.0"', 'iOS: "26.0"')
    info = app/"Support/Info.plist"
    plist = plistlib.loads(info.read_bytes())
    plist.update(CFBundleName="NXForgeGG", CFBundleDisplayName="NXForgeGG", MinimumOSVersion="26.0",
                 IBNXReportEmail="", CFBundleDevelopmentRegion="ru")
    plist["CFBundleLocalizations"].insert(0, "ru")
    plist["BGTaskSchedulerPermittedIdentifiers"] = [
        item.replace("dev.ibuilder.app", ID) for item in plist["BGTaskSchedulerPermittedIdentifiers"]
    ]
    plist["CFBundleURLTypes"][0].update(CFBundleURLName=ID, CFBundleURLSchemes=["nxforge"])
    for key in ("NSPhotoLibraryAddUsageDescription", "NSLocalNetworkUsageDescription"):
        plist[key] = plist[key].replace("iBuilderNX", "NXForgeGG")
    info.write_bytes(plistlib.dumps(plist, sort_keys=False))
    replace_once(app/"System/SideStoreCertImport.swift", 'static let callbackScheme = "ibuildernx"',
                 'static let callbackScheme = "nxforge"')
    replace_once(app/"Engine/BackgroundTaskIDs.swift", 'bundleID ?? "dev.ibuilder.app"', f'bundleID ?? "{ID}"')
    # Preserve the underlying tab keys used by Siri, keyboard shortcuts and navigation.
    lang = app/"Library/LanguageChoiceLogic.swift"
    replace_once(lang, 'static let codes = ["fr", "en"', 'static let codes = ["ru", "fr", "en"')
    replace_once(lang, '        return "en"\n    }\n\n    /// A shipped language',
                 '        return "ru"\n    }\n\n    /// A shipped language')
    root = app/"App/RootView.swift"
    replace_once(root, "        return .library\n    }", "        return .build\n    }")
    replace_once(root, "private let tabs = RootView.Tab.allCases",
                 "private let tabs: [RootView.Tab] = [.build, .library, .settings]")
    for key, old, new in (("library","Bibliothèque","Игры"),("settings","Réglages","Настройки"),("build","Build","Сборка")):
        replace_once(root, f'case .{key}: "{old}"', f'case .{key}: "{new}"')
    picker = app/"System/PickerPresenter.swift"
    store = app/"Engine/LibraryStore.swift"
    replace_once(store, """            // A built game is `<TitleID>/` (16 hex digits).  A folder that carries a name.txt or a
            // game.tsv is a game whatever its id length — the slot games an IPA embeds keep the id
            // they were built under, and a hand-copied folder has to stay visible.
            let hasIdentity = fm.fileExists(atPath: dir.appendingPathComponent("name.txt").path)
                || fm.fileExists(atPath: dir.appendingPathComponent("game.tsv").path)
            guard id.count >= 8 || hasIdentity else { return nil }""",
                 """            guard ForgePort.isInstalledDirectory(dir, hasBuild:
                BuildSlots.isActive(id) || BuildSlots.hasSlot(id)) else { return nil }""")
    replace_once(store, "        try? fm.removeItem(at: URL(fileURLWithPath: entry.id))",
                 """        let file = URL(fileURLWithPath: entry.id)
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true else { return }
        try? fm.removeItem(at: file)""")
    replace_once(store, "    func refresh() {", """    var forgeNestedImages: [URL] = []

    func refresh() {
        let nested = forgeNestedImages""")
    replace_once(store, "let scannedImports = Self.scanImportsOffMain()",
                 "let scannedImports = Self.scanImportsOffMain(nested: nested)")
    replace_once(store, "nonisolated static func scanImportsOffMain() -> [ImportEntry] {",
                 "nonisolated static func scanImportsOffMain(nested: [URL] = []) -> [ImportEntry] {")
    replace_once(store, "        var files: [URL] = []", """        var files = nested.filter { file in
            ForgePort.isInsideGames(file, target: Engine.gamesDir) &&
                (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }""")
    replace_once(store, "        return files.compactMap { url in", """        var seen = Set<String>()
        return files.compactMap { url in
            guard seen.insert(url.standardizedFileURL.path).inserted else { return nil }""")
    library_view = app/"Library/LibraryView.swift"
    replace_once(library_view, "    @State private var grid = UIPrefs.libraryGrid",
                 "    @State private var forgeScan = UUID()\n    @State private var grid = UIPrefs.libraryGrid")
    replace_once(library_view, "                    PreparingBanner(games: games)",
                 """                    PreparingBanner(games: games)
                    ForgeLibraryPorts(revision: forgeScan)""")
    replace_once(library_view, ".refreshable { games.scan(); library.refresh(); sources.refreshAll() }",
                 ".refreshable { forgeScan = UUID(); games.scan(); library.refresh(); sources.refreshAll() }")
    replace_once(library_view, "            gridButtons(item)", """            if item.forgePossibleLauncher {
                if let path = item.forgeLauncherPath {
                    Text(path).font(.caption2).foregroundStyle(Theme.muted).lineLimit(2).truncationMode(.middle)
                }
                ForgeLauncherButton(item: item)
            }
            gridButtons(item)""")
    replace_once(picker, "                guard let adopted = TemporaryImportCleanup.adopt(url)", """                let folder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                if folder || ForgePort.isPort(url) {
                    handler?(url)
                    continue
                }
                guard let adopted = TemporaryImportCleanup.adopt(url)""")
    build = app/"Build/BuildView.swift"
    replace_once(build, """            library.registerPicked(url)
            games.scan()
            library.refresh()""", """            if ForgePort.isPort(url) || url.hasDirectoryPath || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                portQueue.append(url)
                nextPort()
            } else {
                library.registerPicked(url)
                games.scan()
            }""")
    replace_once(build, "    @State private var activeTab:", """    @State private var advanced = false
    @State private var portQueue: [URL] = []
    @State private var portSelection: ForgePort.Selection?
    @State private var chosenPath: String?
    @State private var preparingPort = false
    @State private var activeTab:""")
    replace_once(build, "        .scrollIndicators(.hidden)\n        .onAppear { applyRequestedBuildTab()", """        .scrollIndicators(.hidden)
        .sheet(item: $portSelection, onDismiss: {
            let path = chosenPath
            chosenPath = nil
            if path == nil && !portQueue.isEmpty { portQueue.removeFirst() }
            nextPort(selected: path)
        }) { selection in
            ForgePortPicker(selection: selection) { chosenPath = $0 }
        }
        .onAppear { applyRequestedBuildTab()""")
    replace_once(build, "    private func presentPicker() {", """    private func nextPort(selected: String? = nil) {
        guard !preparingPort, portSelection == nil, let url = portQueue.first else { return }
        preparingPort = true
        shelf.notice = "Проверка игры и подготовка ресурсов…"
        let destination = Engine.gamesDir
        Task { @MainActor in
            do {
                let prepared = try await ForgePort.worker.prepare(url, target: destination, selected: selected)
                library.registerPicked(prepared?.archive ?? url)
                shelf.notice = prepared?.summary
                games.scan()
            } catch let request as ForgePort.Selection {
                shelf.notice = nil
                preparingPort = false
                portSelection = request
                return
            } catch {
                shelf.notice = "Не удалось добавить игру. " + error.localizedDescription
            }
            portQueue.removeFirst()
            preparingPort = false
            nextPort()
        }
    }

    private func presentPicker() {""")
    replace_once(build, "                header(local: all.count", """                if !advanced {
                    ForgeDashboard(items: all, pick: addFile, advanced: { advanced = true },
                                   cancel: { confirmCancel = true }, log: { showLog = true })
                } else {
                    Button { advanced = false } label: {
                        Label("К компилятору", systemImage: "chevron.backward")
                    }
                header(local: all.count""")
    replace_once(build, "                    transfersContent(downloading: downloading, cloudOnly: cloudOnly)",
                 "                    transfersContent(downloading: downloading, cloudOnly: cloudOnly)\n                }")
    replace_once(build, '        if want == "transfers" {', '        advanced = true\n        if want == "transfers" {')
    replace_once(build, r' : lines.joined(separator: "\n")))',
                 r' : ForgeRussian.display(lines.joined(separator: "\n"))))')
    theme = app/"App/Theme.swift"
    for name, old, new in [("ground","0E0E12","080B0D"),("surface","19191F","161A1C"),
                           ("raised","25252B","252B2C"),("sheet","121217","101416"),
                           ("accent","EFB15A","56FBC7"),("deepAccent","C98F4A","22C996"),("onAccent","14100A","031A13")]:
        replace_once(theme, f"static let {name} = Color(hex: 0x{old})", f"static let {name} = Color(hex: 0x{new})")
    replace_once(theme, "        ground.ignoresSafeArea()", """        ZStack {
            ground
            RadialGradient(colors: [accent.opacity(0.13), .clear], center: .topLeading,
                           startRadius: 0, endRadius: 430)
        }.ignoresSafeArea()""")
    writer = app/"System/IPAExport.swift"
    replace_once(root, '.sheet(item: $shelf.exporting) { game in ExportSheet(game: game) }',
                 '.sheet(item: $shelf.exporting) { game in ForgeExport(game: game).environmentObject(chain) }')
    replace_once(writer, 'else if embedding, romfsKind == "descriptor2" {',
                 'else if embedding, romfsKind == "descriptor2" || romfsKind == "descriptor1" {')
    replace_once(writer, '(embed && kind == "descriptor2" ? tmpImage : nil)',
                 '(embed && (kind == "descriptor1" || kind == "descriptor2") ? tmpImage : nil)')
    replace_once(writer, '; _ = Engine.loadDirectKeys(reason: "export")',
                 '; if kind == "descriptor2" { _ = Engine.loadDirectKeys(reason: "export") }')
    replace_once(writer, 'final class IPAExport: ObservableObject {',
                 'final class IPAExport: ObservableObject {\n    var classicTarget: ClassicTarget?')
    replace_once(writer, 'c.raw.out_dir = c.str(Self.exportsDir.path)',
                 """let destination = classicTarget.map { Self.exportsDir.appendingPathComponent($0.folder, isDirectory: true) } ?? Self.exportsDir
        c.raw.out_dir = c.str(destination.path)""")
    strings(app/"Localization")
    for source in (ROOT/"App").glob("*.swift"):
        shutil.copyfile(source, app/"App"/source.name)
    verify = base/"scripts/verify-ipa.sh"
    replace_once(verify, 'EXPECT_ID="dev.ibuilder.app"', f'EXPECT_ID="{ID}"')
    replace_once(verify, 'EXPECT_NAME="iBuilderNX"', 'EXPECT_NAME="NXForgeGG"')


if __name__ == "__main__":
    action, checkout = sys.argv[1:]
    {"native": native, "ui": ui}[action](Path(checkout))
