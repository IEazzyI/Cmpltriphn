"""Apply the NXForge UI to a clean, pinned iBuilderNX checkout before XcodeGen."""
import json
import plistlib
import re
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ID = "com.ieazzyi.nxforge"
VERSION = "0.1.0"


def replace_once(path, old, new):
    text = path.read_text()
    if text.count(old) != 1:
        raise RuntimeError(f"Source drift in {path}: expected one {old[:65]!r}")
    path.write_text(text.replace(old, new))


def native(base):
    # Keep games exported by a second installed compiler independent of NXForge.
    replace_once(base/"crates/ibuilder-export/src/lib.rs",
                 'pub const BUNDLE_ID_PREFIX: &str = "dev.ibuildernx.game";',
                 f'pub const BUNDLE_ID_PREFIX: &str = "{ID}.game";')


def strings(loc):
    translations = json.loads((ROOT/"App/Russian.json").read_text())
    ru = loc/"ru.lproj"
    ru.mkdir(exist_ok=True)
    # Start with complete tables so secondary controls never fall back to raw keys.
    for item in loc.glob("*.lproj/InfoPlist.strings"):
        item.write_text(item.read_text().replace("iBuilderNX", "NXForge"))
    en = loc/"en.lproj"
    seen = set()
    def translated(m):
        key, raw = m.groups()
        if key in translations:
            new = translations[key]
            if re.findall(r"%[\w$]*[@a-zA-Z]", key) != re.findall(r"%[\w$]*[@a-zA-Z]", new):
                raise ValueError(f"Format specifiers changed for {key}")
            seen.add(key)
            return f'"{key}" = {json.dumps(new, ensure_ascii=False)};'
        return f'"{key}" = "{raw.replace("iBuilderNX", "NXForge").replace("dev.ibuildernx.game", ID+".game")}";'
    original = (en/"Localizable.strings").read_text()
    result = re.sub(r'^"((?:[^"\\]|\\.)*)" = "(.*)";$', translated, original, flags=re.M)
    if set(translations) != seen:
        raise ValueError(f"Unknown localization keys: {set(translations) - seen}")
    (ru/"Localizable.strings").write_text(result)
    (ru/"InfoPlist.strings").write_text(
        '"CFBundleDisplayName" = "NXForge";\n"CFBundleName" = "NXForge";\n'
        '"NSLocalNetworkUsageDescription" = "Локальная сеть нужна для игры по Wi-Fi и подключения к выбранному хранилищу.";\n'
        '"NSPhotoLibraryAddUsageDescription" = "NXForge сохраняет снимки экрана и записи игр в Фото.";\n')
    (ru/"AppShortcuts.strings").write_text(
        '"Optimiser le stockage dans ${applicationName}" = "Освободить место в ${applicationName}";\n'
        '"Préparer les shaders dans ${applicationName}" = "Подготовить шейдеры в ${applicationName}";\n'
        '"Vérifier l\'export IPA dans ${applicationName}" = "Проверить экспорт IPA в ${applicationName}";\n')
    print(f"Russian overrides: {len(seen)}")


def ui(base):
    project = base/"ios-app/project.yml"
    app = base/"ios-app/HyperCore"
    replace_once(project, "PRODUCT_BUNDLE_IDENTIFIER: dev.ibuilder.app", "PRODUCT_BUNDLE_IDENTIFIER: "+ID)
    replace_once(project, 'MARKETING_VERSION: "0.2.6"', f'MARKETING_VERSION: "{VERSION}"')
    replace_once(project, 'iOS: "17.0"', 'iOS: "26.0"')
    info = app/"Support/Info.plist"
    plist = plistlib.loads(info.read_bytes())
    plist.update(CFBundleName="NXForge", CFBundleDisplayName="NXForge", MinimumOSVersion="26.0",
                 IBNXReportEmail="", CFBundleDevelopmentRegion="ru")
    plist["CFBundleLocalizations"].insert(0, "ru")
    plist["BGTaskSchedulerPermittedIdentifiers"] = [
        item.replace("dev.ibuilder.app", ID) for item in plist["BGTaskSchedulerPermittedIdentifiers"]
    ]
    plist["CFBundleURLTypes"][0].update(CFBundleURLName=ID, CFBundleURLSchemes=["nxforge"])
    for key in ("NSPhotoLibraryAddUsageDescription", "NSLocalNetworkUsageDescription"):
        plist[key] = plist[key].replace("iBuilderNX", "NXForge")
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
    build = app/"Build/BuildView.swift"
    replace_once(build, "    @State private var activeTab:", """    @State private var advanced = false
    @State private var activeTab:""")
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
    theme = app/"App/Theme.swift"
    for name, old, new in [("ground","0E0E12","070D17"),("surface","19191F","111B28"),
                           ("raised","25252B","1B2C40"),("sheet","121217","0D1724"),
                           ("accent","EFB15A","64DFEF"),("deepAccent","C98F4A","43C9DE"),("onAccent","14100A","041A24")]:
        replace_once(theme, f"static let {name} = Color(hex: 0x{old})", f"static let {name} = Color(hex: 0x{new})")
    replace_once(theme, "        ground.ignoresSafeArea()", """        ZStack {
            ground
            RadialGradient(colors: [accent.opacity(0.13), .clear], center: .topLeading,
                           startRadius: 0, endRadius: 430)
        }.ignoresSafeArea()""")
    strings(app/"Localization")
    for source in (ROOT/"App").glob("*.swift"):
        shutil.copyfile(source, app/"App"/source.name)
    verify = base/"scripts/verify-ipa.sh"
    replace_once(verify, 'EXPECT_ID="dev.ibuilder.app"', f'EXPECT_ID="{ID}"')
    replace_once(verify, 'EXPECT_NAME="iBuilderNX"', 'EXPECT_NAME="NXForge"')


if __name__ == "__main__":
    action, checkout = sys.argv[1:]
    {"native": native, "ui": ui}[action](Path(checkout))
