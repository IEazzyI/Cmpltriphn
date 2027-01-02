"""Inspect the final ZIP, not just Xcode's products."""
import hashlib
import plistlib
import sys
import zipfile
from pathlib import PurePosixPath
from prepare import ID, VERSION


def check(ok, message):
    if not ok:
        raise ValueError(message)


def verify(path):
    prefix = "Payload/NXForgeGG.app/"
    with zipfile.ZipFile(path) as z:
        check(z.testzip() is None, "IPA failed CRC validation")
        names = set(z.namelist())
        check(len(names) == len(z.infolist()), "Duplicate ZIP member")
        for name in names:
            p = PurePosixPath(name)
            check(not p.is_absolute() and ".." not in p.parts, "Unsafe ZIP path")
            check(p.suffix.lower() not in {".keys", ".p12", ".pfx", ".nsp", ".nsz", ".nup", ".xci",
                                          ".nca", ".mobileprovision", ".img"}, f"Personal data: {name}")
            check("ExportedGame" not in p.parts and "SlotGames" not in p.parts, f"Unexpected game: {name}")
        info = plistlib.loads(z.read(prefix+"Info.plist"))
        check(set(info.get("UIDeviceFamily", [])) == {1, 2}, "Expected iPhone and iPad support")
        check((info["CFBundleIdentifier"], info["CFBundleDisplayName"], info["CFBundleShortVersionString"])
              == (ID, "NXForgeGG", VERSION), "Unexpected application identity")
        check(info["CFBundleURLTypes"][0]["CFBundleURLSchemes"] == ["nxforge"], "Callback collision")
        check(all(i.startswith(ID+".") for i in info["BGTaskSchedulerPermittedIdentifiers"]), "Background IDs")
        check({"audio", "processing"}.issubset(info.get("UIBackgroundModes", [])), "PiP or background processing missing")
        for rel in (info["CFBundleExecutable"], "host-prebuilt.dylib",
                    "Frameworks/RyujinxShaderBridge.framework/RyujinxShaderBridge",
                    "Frameworks/OpenSSL.framework/OpenSSL", "ru.lproj/Localizable.strings", "Licenses/LICENSE"):
            check(z.getinfo(prefix+rel).file_size > 0, "Empty dependency: "+rel)
        hb = plistlib.loads(z.read(prefix+"HyperBuild.plist"))
        check(hb["rust_shader_chain"] == hb["shader_chain"] == "802d58183c87", "Shader ABI mismatch")
        check(hb["host_sha256"] == hashlib.sha256(z.read(prefix+"host-prebuilt.dylib")).hexdigest(), "Host hash mismatch")
        count = sum(n.startswith(prefix+"dm/games/") and n.endswith("/game.tsv") for n in names)
        check(count > 0, "No game profiles")
        check(any(n.startswith(prefix+"dm/font/") and n.endswith(".ttf") for n in names), "Missing fonts")
        print(f"Verified NXForgeGG {VERSION}, {count} profiles, shader ABI {hb['shader_chain']}")


if __name__ == "__main__":
    verify(sys.argv[1])
