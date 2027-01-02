import hashlib
import plistlib
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"Build"))
from identity import stamp
from verify import ID, VERSION, verify


class Verification(unittest.TestCase):
    def fixture(self, families=(1, 2), modes=("audio", "processing"), **extra):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        path = Path(tmp.name)/"Test.ipa"
        items = {
            "Info.plist": plistlib.dumps(dict(
                UIBackgroundModes=list(modes), UIDeviceFamily=list(families), CFBundleDisplayName="NXForgeGG", CFBundleIdentifier=ID, CFBundleExecutable="HyperCore",
                CFBundleShortVersionString=VERSION, CFBundleURLTypes=[dict(CFBundleURLSchemes=["nxforge"])],
                BGTaskSchedulerPermittedIdentifiers=[ID+".build.*"])),
            "HyperBuild.plist": plistlib.dumps(dict(
                rust_shader_chain="802d58183c87", shader_chain="802d58183c87",
                host_sha256=hashlib.sha256(b"host").hexdigest())),
            "host-prebuilt.dylib": b"host",
            "HyperCore": b"test",
            "Frameworks/RyujinxShaderBridge.framework/RyujinxShaderBridge": b"test",
            "Frameworks/OpenSSL.framework/OpenSSL": b"test",
            "dm/games/sample/game.tsv": b"test",
            "dm/font/sample.ttf": b"test",
            "ru.lproj/Localizable.strings": b"test",
            "Licenses/LICENSE": b"test",
        }
        items.update(extra)
        with zipfile.ZipFile(path, "w") as archive:
            for k, v in items.items():
                if v is not None:
                    archive.writestr("Payload/NXForgeGG.app/"+k, v)
        return path

    def test_host_provenance(self):
        with tempfile.TemporaryDirectory() as d:
            app = Path(d)
            host = app/"host-prebuilt.dylib"
            archive = app/"base.ipa"
            data = b"host-802d58183c87"
            meta = dict(shader_chain="802d58183c87", rust_shader_chain="802d58183c87",
                        host_sha256="prepack", app_build="123-abc")
            with zipfile.ZipFile(archive, "w") as z:
                z.writestr("Payload/HyperCore.app/host-prebuilt.dylib", data)
                z.writestr("Payload/HyperCore.app/HyperBuild.plist", plistlib.dumps(meta))
            host.write_bytes(data)
            stamp(archive, app)
            self.assertEqual(plistlib.loads((app/"HyperBuild.plist").read_bytes())["host_sha256"],
                             hashlib.sha256(data).hexdigest())
            host.write_bytes(data+b"extra")
            with self.assertRaises(ValueError):
                stamp(archive, app)

    def test_valid_structure(self):
        verify(self.fixture())

    def test_pip_and_background_processing(self):
        for modes in [(), ("audio",), ("processing",)]:
            with self.subTest(modes=modes), self.assertRaisesRegex(ValueError, "PiP"):
                verify(self.fixture(modes=modes))

    def test_no_personal_files(self):
        for name in ("prod.keys", "user.P12", "game.Nsp", "ExportedGame/manifest.tsv", "../payload"):
            with self.subTest(name=name), self.assertRaises(ValueError):
                verify(self.fixture(**{name: b"x"}))

    def test_requires_both_families(self):
        for families in [(1,), (2,), ()]:
            with self.assertRaises(ValueError):
                verify(self.fixture(families=families))

    def test_missing_or_changed_components(self):
        for name, content in [("host-prebuilt.dylib", b"changed"), ("dm/font/sample.ttf", None),
                              ("dm/games/sample/game.tsv", None), ("HyperCore", b""),
                              ("Frameworks/OpenSSL.framework/OpenSSL", None)]:
            with self.subTest(name=name), self.assertRaises((ValueError, KeyError)):
                verify(self.fixture(**{name: content}))


if __name__ == "__main__":
    unittest.main()
