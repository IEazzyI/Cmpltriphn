"""Synthetic Mach-O tests. No game, keys, Apple tools or network are required."""
import importlib.util
import plistlib
from pathlib import Path
import struct
import sys
import tempfile
import unittest
import zlib

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('nxprepare', ROOT/'Build/Player/prepare.py')
player = importlib.util.module_from_spec(spec)
spec.loader.exec_module(player)
spec = importlib.util.spec_from_file_location('freezer', ROOT/'Build/Player/freeze.py')
freezer = importlib.util.module_from_spec(spec)
from unittest.mock import patch
with patch.dict(sys.modules, {'prepare':player}):
    spec.loader.exec_module(freezer)


class PlayerTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.app = self.root/'DmIOS.app'
        (self.app/'dm').mkdir(parents=True)
        (self.root/'LICENSE').write_text('MIT')
        (self.app/'dm'/'launcher.json').write_text('{}')
        (self.app/'Info.plist').write_bytes(plistlib.dumps(
            dict(CFBundleExecutable='DmIOS', MinimumOSVersion='16.1', DMTitleID=player.TID)))
        self.file = self.app/'DmIOS'
        self.slots = {'main':(2,1), 'sdk':(1,1)}
        self.ctx = patch.object(freezer, 'SLOTS', self.slots)
        self.ctx.start()
        self.addCleanup(self.ctx.stop)

    def emit(self, signed=False, target=0x100100, missing=False, perm=7):
        commands=[struct.pack('<6I',0x32,24,2,target,0x1b0000,0)]
        if signed:
            commands.append(struct.pack('<4I',0x1d,16,0,0))
        pos=0x4000
        for m,(x,w) in self.slots.items():
            for seg,sect,size in [('__TEXT','__dm'+m+'img',x<<20),('__DM'+m+'W','__img',w<<20),('__DATA_CONST','__dm'+m+'plen',8)]:
                if missing and sect=='__dmsdkimg':continue
                seg=seg.encode()
                commands.append(struct.pack('<II16sQQQQIIII',0x19,152,seg,pos,size,pos,size,perm,5,1,0)+
                                struct.pack('<16s16sQQIIIIIIII',sect.encode(),seg,pos,size,pos,14,0,0,0,0,0,0))
                pos=(pos+size+16383)&~16383
        h=struct.pack('<8I',0xfeedfacf,0x100000c,0,2,len(commands),sum(map(len,commands)),0,0)
        with self.file.open('wb') as f:
            f.write(h+b''.join(commands))
            f.truncate(pos)

    def test_freeze(self):
        self.emit()
        out=self.root/'out'
        freezer.freeze(self.app,out,self.root)
        self.assertEqual(zlib.decompress((out/'player.z').read_bytes()),self.file.read_bytes())
        self.assertEqual(int((out/'size.txt').read_text()),self.file.stat().st_size)
        self.assertEqual(plistlib.loads((out/'Player.plist').read_bytes())['MinimumOSVersion'],'16.1')

    def test_bad_templates(self):
        for opts in [dict(target=0x1a0000),dict(perm=5),dict(missing=True),dict(signed=True)]:
            with self.subTest(opts=opts):
                self.emit(**opts)
                with self.assertRaises((ValueError, KeyError)):
                    freezer.verify_executable(self.file)
        self.emit()
        with self.file.open('r+b') as f:
            f.seek(0x4010)
            f.write(b'x')
        with self.assertRaises(ValueError):freezer.verify_executable(self.file)

    def test_version_mismatch(self):
        self.emit()
        (self.app/'Info.plist').write_bytes(plistlib.dumps(
            dict(CFBundleExecutable='DmIOS',MinimumOSVersion='26.0',DMTitleID=player.TID)))
        with self.assertRaises(ValueError):freezer.freeze(self.app,self.root/'out',self.root)

    def test_slot_names(self):
        asm=''.join(player.assembly())
        for m in ['main','sdk']:
            for sect in ['__TEXT,__dm'+m+'img','__DM'+m+'W,__img','__DATA_CONST,__dm'+m+'plen']:
                self.assertEqual(asm.count(sect),1)

    def test_source_drift(self):
        with self.assertRaises(ValueError):player.patch_vk('wrong ABI')

if __name__ == '__main__':unittest.main()
