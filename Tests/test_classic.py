import io
import plistlib
import unittest
import zipfile
from Build.classic import plan, verify


class ClassicTests(unittest.TestCase):
    def test_targets(self):
        self.assertEqual(plan("nx1-13-11-17-16"), (16, 1))
        self.assertEqual(plan("nx1-11-11-17-17"), (17, 0))
        for bad in ("nx1-11-14-18-26", "nx1-10-13-16-17", "../"):
            with self.assertRaises(ValueError):
                plan(bad)

    def test_player(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            z.writestr("Payload/P.app/Info.plist", plistlib.dumps(
                dict(MinimumOSVersion="16.1", CFBundleExecutable="P")))
            z.writestr("Payload/P.app/P", b"fixture")
        verify(buf, (16, 1))
        with self.assertRaises(ValueError):
            verify(buf, (17, 0))


if __name__ == "__main__":
    unittest.main()
