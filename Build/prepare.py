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
VERSION = "0.16.18"


def replace_once(path, old, new):
    text = path.read_text()
    if text.count(old) != 1:
        raise RuntimeError(f"Source drift in {path}: expected one {old[:65]!r}")
    path.write_text(text.replace(old, new))


def compile_sm(out):
    """Emit one freestanding ARM64 function, never a linked host binary."""
    import struct
    import tempfile
    with tempfile.TemporaryDirectory() as work:
        obj = Path(work)/"sm.o"
        subprocess.run(["xcrun", "--sdk", "iphoneos", "clang", "-target", "arm64-apple-ios16.0",
                        "-std=c11", "-O2", "-ffreestanding", "-fno-builtin", "-fno-jump-tables",
                        "-fno-stack-protector", "-fno-unwind-tables", "-mgeneral-regs-only",
                        "-mno-outline-atomics", "-c", str(ROOT/"Build/forge_sm.c"), "-o", str(obj)], check=True)
        data = obj.read_bytes()
    magic, cpu, _, kind, commands = struct.unpack_from("<5I", data)
    if (magic, cpu, kind) != (0xfeedfacf, 0x100000c, 1):
        raise RuntimeError("Expected an arm64 Mach-O object")
    pc = 32
    code = None
    symbols = None
    for _ in range(commands):
        cmd, size = struct.unpack_from("<II", data, pc)
        if cmd == 0x19:  # LC_SEGMENT_64
            count, = struct.unpack_from("<I", data, pc+64)
            for i in range(count):
                at = pc+72+i*80
                if data[at:at+16].rstrip(b"\0") != b"__text":
                    continue
                addr, length, offset, _, _, relocs = struct.unpack_from("<QQIIII", data, at+32)
                if code is not None or addr or relocs or not 4 <= length <= 32768 or length % 4:
                    raise RuntimeError(f"Unexpected SM section layout or {relocs} unresolved relocations")
                code = data[offset:offset+length]
                if len(code) != length:
                    raise RuntimeError("Truncated SM handler")
        elif cmd == 2:  # LC_SYMTAB
            symbols = struct.unpack_from("<4I", data, pc+8)
        pc += size
    if not code or not symbols:
        raise RuntimeError("Missing SM code or symbols")
    symoff, count, strings, _ = symbols
    for i in range(count):
        index, typ, section, _, value = struct.unpack_from("<IBBHQ", data, symoff+16*i)
        if data[strings+index:].split(b"\0",1)[0] == b"_forge_sm" and section == 1 and typ == 15 and value == 0:
            out.write_bytes(code)
            print("Verified libnx SM handler:", len(code), "bytes, no external relocations")
            return
    raise RuntimeError("Unexpected SM entry point")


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
    // One file-backed word survives the host loader until nnMain copies it.
    let mut module = module;
    if libnx {
        if module.image.len() & 7 != 0 { return Err(Fail::new("Unaligned NRO data")); }
        module.image.extend_from_slice(&[0;8]);
    }
    let bss = module.bss as i64 + if libnx { crate::forge_start::EXTRA_BSS } else { 0 };""")
    replace_once(rewrite, "    rw.run()?;\n    rw.finish()", """    rw.run()?;
    if libnx { crate::forge_start::link(&mut rw)?; }
    rw.finish()""")
    compile_sm(rewrite.parent/"forge_sm.bin")
    replace_once(rewrite, "    pub patch_front: Vec<u8>,", """    pub forge_libnx: bool,
    pub forge_ipc: [Option<i64>; 2],
    pub patch_front: Vec<u8>,""")
    replace_once(rewrite, "        patch_front: Vec::new(),", """        forge_libnx: libnx,
        forge_ipc: [None; 2],
        patch_front: Vec::new(),""")
    sites = rewrite.parent/"sites.rs"
    replace_once(sites, "            patch_front: Vec::new(),", """            forge_libnx: false,
            forge_ipc: [None; 2],
            patch_front: Vec::new(),""")
    replace_once(sites, "    fn minimal_rw<'o>(opts: &'o Options) -> Rw<'o> {", """    #[test]
    fn forge_libnx_svc_routing() {
        let opts = Options::default();
        let ins = dis(0xd40003e1, 0x100).unwrap();
        let mut regular = minimal_rw(&opts);
        let pc = site_gate(&mut regular, &ins, "svc", 0x1f).unwrap();
        assert_eq!(pc, regular.patch_off);
        assert_eq!(regular.forge_ipc, [None; 2]);
        let mut port = minimal_rw(&opts);
        port.forge_libnx = true;
        site_gate(&mut port, &ins, "svc", 1).unwrap();
        assert_eq!(port.forge_ipc, [None; 2]);
        let handler = port.here();
        for arg in [0x15, 0x1f, 0x21, 0x16, 0x13, 0x14, 0x17, 0x18, 0x11, 0x12, 0x45] {
            let start = site_gate(&mut port, &ins, "svc", arg).unwrap();
            assert_eq!(port.forge_ipc, [Some(handler), None]);
            assert!(start > handler);
        }
        assert_eq!(port.gates.len(), 13);
        assert_eq!(port.gates.iter().filter(|g| g.arg == 0x18).count(), 2); // fallback handles still reach the host
    }

    fn minimal_rw<'o>(opts: &'o Options) -> Rw<'o> {""")
    replace_once(sites, """pub fn site_gate(rw: &mut Rw, ins: &Ins, kind: &'static str, arg: i64) -> Res<i64> {
    let start = rw.here();""", """pub fn site_gate(rw: &mut Rw, ins: &Ins, kind: &'static str, arg: i64) -> Res<i64> {
    let start = if rw.forge_libnx && kind == "svc" && matches!(arg, 0x15 | 0x1f | 0x21 | 0x16 | 0x13 | 0x14 | 0x17 | 0x18 | 0x11 | 0x12 | 0x45) {
        crate::forge_start::ipc_site(rw, arg as u32, ins.address + 4)?
    } else { rw.here() };""")
    replace_once(crates/"ibuilder-pipeline/src/boot.rs", "    apply_heap_check(ctx);",
                 "    apply_heap_check(ctx);\n    crate::forge_heap::ensure(ctx);")
    replace_once(crates/"ibuilder-pipeline/src/boot.rs", "    set_game_env(ctx);",
                 '    set_game_env(ctx);\n    ctx.env.set("NXFORGE_NRO_TITLE", ctx.title_id().as_deref().unwrap_or(""));')
    pipeline = crates/"ibuilder-pipeline/src/rewrite.rs"
    replace_once(pipeline, "    h.update(version.as_bytes());", r"""    h.update(version.as_bytes());
    if src.file_name().and_then(|s| s.to_str()) == Some("main") {
        let mut hdr = [0u8; 20];
        if fs::File::open(src)?.read_exact(&mut hdr).is_ok() && &hdr[16..] == b"NRO0" {
            h.update(b"\0forge-libnx-v10-libnx-vi-renderer");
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
    subprocess.run(["patch", "-p1", "-i", str(ROOT/"Build/shader-speed.patch")], cwd=base, check=True)
    port_native(base)
    subprocess.run(["patch", "-p1", "-i", str(ROOT/"Build/nro.patch")], cwd=base, check=True)
    shutil.copyfile(ROOT/"Build/nro.rs", base/"crates/ibuilder-pipeline/src/nro.rs")
    pipeline = base/"crates/ibuilder-pipeline/src"
    shutil.copyfile(ROOT/"Build/forge_heap.rs", pipeline/"forge_heap.rs")
    replace_once(pipeline/"lib.rs", "pub mod nro;", "pub mod nro;\nmod forge_heap;")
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
        def display(m):
            value = m[2].replace("ibuilder_create", "NXForgeGG").replace("dev.ibuildernx.game", ID+".game")
            value = re.sub(r"(?i)\biBuilder(?:NX)?\b", "NXForgeGG", value)
            value = re.sub(r"(?i)\b(?:seedds/)?(?:nxnative|nx2apple|hc-nv2msl)\b", "Classic", value)
            return m[1]+value+'";'
        table.write_text(re.sub(r'^("(?:[^"\\]|\\.)*"\s*=\s*")(.*)";$', display, table.read_text(), flags=re.M))
    print(f"Russian overrides: {len(seen)}")


def brand_ui(app):
    # Keep Swift localization keys paired with their translated tables.
    # Do not rename ABI symbols, stored preferences, service IDs or URLs.
    product = re.compile(r"(?<![\w/])iBuilder(?:NX)?\b")
    for ext in ("swift", "strings", "m", "mm"):
        for source in app.rglob("*." + ext):
            if "Licenses" in source.parts or source.name == "LicensesView.swift":
                continue
            before = source.read_text()
            after = product.sub("NXForgeGG", before)
            if before != after:
                source.write_text(after)

    # Old engine logs can contain mixed-case names and C symbol prefixes.
    # Only change the presentation copy, after privacy redaction on export.
    replace_once(app/"System/LogRedactor.swift", "        return redactPublicIPv4(s)", """
        return displayText(redactPublicIPv4(s))
    }

    static func displayText(_ text: String) -> String {
        text.replacingOccurrences(of: "ibuilder(?:nx)?", with: "NXForgeGG",
                                  options: [.regularExpression, .caseInsensitive])""")
    replace_once(app/"Engine/LogPane.swift", "Text(verbatim: tail(text))",
                 "Text(verbatim: LogRedactor.displayText(tail(text)))")
    replace_once(app/"System/DiagnosticLogs.swift", 'return s.isEmpty ? "NXForgeGG" : s',
                 'return s.isEmpty ? "NXForgeGG" : LogRedactor.displayText(s)')
    for name in ("AirReportLogic", "DiagnosticLogs"):
        if re.search("ibuilder", (app/"System"/(name+".swift")).read_text(), re.I):
            raise RuntimeError(f"Old diagnostics branding in {name}")


def ui(base):
    subprocess.run(["patch", "-p1", "-i", str(ROOT/"Build/reactor.patch")], cwd=base,check=True)
    for patch in ("buttons", "permissions", "shader-player", "romfs-export"):
        subprocess.run(["patch", "-p1", "-i", str(ROOT/f"Build/{patch}.patch")], cwd=base, check=True)
    # Keep exported RomFS image paired with the IPA by filename.
    export_source = base/"ios-app/HyperCore/System/IPAExport.swift"
    replace_once(export_source,
                 '    nonisolated static func companionDir(for game: GameEntry) -> URL {\\n        exportsDir.appendingPathComponent(ExportedGame.companionFolderName(name: game.name, titleId: game.id), isDirectory: true)\\n    }'.replace('\\n', '\n'),
                 '''    nonisolated static func companionDir(for game: GameEntry) -> URL {
        exportsDir.appendingPathComponent(ExportedGame.companionFolderName(name: game.name, titleId: game.id), isDirectory: true)
    }

    // An exported external image is identifiable beside its matching IPA.
    nonisolated static func companionImageName(ipaPath: String) -> String {
        let base = URL(fileURLWithPath: ipaPath).deletingPathExtension().lastPathComponent
        return (base.isEmpty ? "Game" : base) + ".RomFS.img"
    }''')
    replace_once(export_source, '        let folder = Self.companionDir(for: game)\\n        let besideImage ='.replace('\\n','\n'),
                 '        let folder = Self.companionDir(for: game)\\n        let imageName = Self.companionImageName(ipaPath: plan?.ipa ?? (game.name + ".ipa"))\\n        let besideImage ='.replace('\\n','\n'))
    replace_once(export_source, 'folder.appendingPathComponent("RomFS.img") : nil', 'folder.appendingPathComponent(imageName) : nil')
    replace_once(export_source, 'nonisolated static func writeCompanions(game: GameEntry, folder: URL, romfs: URL?, linkRomfsFrom: URL?, shaders: Bool,',
                 'nonisolated static func writeCompanions(game: GameEntry, folder: URL, imageName: String, romfs: URL?, linkRomfsFrom: URL?, shaders: Bool,')
    replace_once(export_source, 'let romfsDest = folder.appendingPathComponent("RomFS.img")',
                 'let romfsDest = folder.appendingPathComponent(imageName)')
    replace_once(export_source, 'Self.writeCompanions(game: game, folder: folder, romfs: besideImage, linkRomfsFrom: linkRomfs,',
                 'Self.writeCompanions(game: game, folder: folder, imageName: imageName, romfs: besideImage, linkRomfsFrom: linkRomfs,')
    project = base/"ios-app/project.yml"
    app = base/"ios-app/HyperCore"
    for header in ("ForgeDisplay.h","ForgeRenderer.h","ForgeServices.h"):
        shutil.copyfile(ROOT/"Build"/header, app/"App"/header)
    shutil.copyfile(ROOT/"Build/ForgeAudio.h", app/"App/ForgeAudio.h")
    shutil.copyfile(ROOT/"Build/ForgeFS.h", app/"App/ForgeFS.h")
    shutil.copyfile(ROOT/"Build/ForgeIO.m", app/"App/ForgeIO.m")
    shutil.copyfile(ROOT/"Build/forge_sm.c", app/"App/ForgeSM.h")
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
    modes = plist.setdefault("UIBackgroundModes", [])
    if "audio" not in modes:
        modes.append("audio")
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
    screen = app/"Build/BuildScreen.swift"
    replace_once(screen, "        if finishedOK { return 1 }", """        if finishedOK { return 1 }
        if chain.running, let c = BuildClock.shaderCounter(chain.stageText), c.total > 0 {
            return ForgeRules.fraction(Double(c.done) / Double(c.total))
        }""")
    replace_once(screen, "                        ring(now: now)", """                        if chain.running { ForgePiPControls(chain: chain, compact: true) }
                        ring(now: now)""")
    # Report real shader progress at sufficient resolution for large games.
    bg = app/"Build/BackgroundBuild.swift"
    replace_once(bg, "private static let units: Int64 = 10_000", "private static let units: Int64 = 1_000_000")
    replace_once(bg, "        let rawStage = snap.text.isEmpty ? String(localized: \"Démarrage\") : snap.text", r'''        let rawStage: String
        if let counter = BuildClock.shaderCounter(snap.text), counter.total > 0 {
            rawStage = "Шейдеры \(counter.done)/\(counter.total)"
        } else {
            rawStage = snap.text.isEmpty ? String(localized: "Démarrage") : snap.text
        }''')
    replace_once(bg, """        let end = Self.stageEndUnits(index: snap.stageIndex, count: snap.stageCount)
        var next = max(lastUnits, real)
        if next == lastUnits, Date().timeIntervalSince(lastAdvance) >= 3, lastUnits + 1 < end { next = lastUnits + 1 }""",
                 "        let next = max(lastUnits, real)")
    replace_once(bg, "        let action = state.expired(id: id,", r'''        RunJournal.app("BG: истёк срок фоновой задачи, этап \(snap?.stageIndex ?? 0), нагрев \(BuildHeat.state), остановка запрошена \(stopAlready)")
        let action = state.expired(id: id,''')
    replace_once(app/"Engine/ChainRunner.swift", "        endedAutoResumes = BackgroundBuild.shared.end(success: success)",
                 r'''        RunJournal.app("BG: сборка завершена, код \(lastRC ?? -1), этап \(stageIndex), запрос остановки \(stopRequest)")
        endedAutoResumes = BackgroundBuild.shared.end(success: success)''')
    build = app/"Build/BuildView.swift"
    for view in (build, library_view, root):
        replace_once(view, "    @State private var pickFolder = false",
                     "    @StateObject private var forgeImports = ForgeImports()\n    @State private var pickFolder = false")
        replace_once(view, "        .sheet(item: $folderSheet) { model in", """        .sheet(item: $forgeImports.selection, onDismiss: {
            forgeImports.resume(library, shelf)
        }) { selection in
            ForgePortPicker(selection: selection) { forgeImports.chosen = $0 }
        }
        .sheet(item: $folderSheet) { model in""")
        replace_once(view, "if case .success(let url) = result { folderSheet = FolderImportModel(folder: url) }",
                     """if case .success(let url) = result {
                forgeImports.folder(url, library: library, shelf: shelf) {
                    folderSheet = FolderImportModel(folder: url)
                }
            }""")
        scan = "GamesFolder.shared" if view == root else "games"
        indent = " " * (20 if view == root else 12)
        replace_once(view, f"library.registerPicked(url)\n{indent}{scan}.scan()\n{indent}library.refresh()",
                     "forgeImports.add(url, library: library, shelf: shelf)")
    replace_once(root, "            let inbox = url.standardizedFileURL", """            if url.isFileURL && ForgePort.isPort(url) {
                forgeImports.add(url, library: library, shelf: shelf)
                return
            }
            let inbox = url.standardizedFileURL""")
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
    brand_ui(app)
    verify = base/"scripts/verify-ipa.sh"
    replace_once(verify, 'EXPECT_ID="dev.ibuilder.app"', f'EXPECT_ID="{ID}"')
    replace_once(verify, 'EXPECT_NAME="iBuilderNX"', 'EXPECT_NAME="NXForgeGG"')


if __name__ == "__main__":
    action, checkout = sys.argv[1:]
    {"native": native, "ui": ui}[action](Path(checkout))
