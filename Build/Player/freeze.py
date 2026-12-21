"""Validate an unsigned device build, compress the empty image for the compiler."""
import plistlib
import shutil
import struct
import sys
import zlib
from pathlib import Path
from prepare import SLOTS, TID


def verify_executable(file):
    with file.open('rb') as f:
        magic, cpu, _, kind, count, size, _, _ = struct.unpack('<8I', f.read(32))
        if (magic, cpu, kind) != (0xfeedfacf, 0x100000c, 2) or size > 2**20:
            raise ValueError('Expected a thin arm64 player')
        data = f.read(size)
        i = 0
        build = False
        slots = {}
        for _ in range(count):
            cmd, n = struct.unpack_from('<II', data, i)
            if n < 8 or n > size - i or cmd == 0x1d:
                raise ValueError('Unexpected command or signed player')
            if cmd == 0x32:
                build = struct.unpack_from('<II', data, i+8) == (2, 0x100100)
            if cmd == 0x19:
                seg = data[i+8:i+24].rstrip(b'\0').decode()
                if seg == '__TEXT' and struct.unpack_from('<II', data, i+56) != (7, 5):
                    raise ValueError('Classic text permissions')
                for j in range(struct.unpack_from('<I', data, i+64)[0]):
                    pos = i+72+80*j
                    sec = data[pos:pos+16].rstrip(b'\0').decode()
                    addr, length, offset = struct.unpack_from('<QQI', data, pos+32)
                    slots[seg, sec] = addr, length, offset
            i += n
        if not build or i != size:
            raise ValueError('Wrong target, expected iOS 16.1')
        for m, (x, w) in SLOTS.items():
            for k, want in [(('__TEXT', '__dm'+m+'img'), x<<20),
                            (('__DM'+m+'W', '__img'), w<<20),
                            (('__DATA_CONST','__dm'+m+'plen'),8)]:
                addr, length, offset = slots[k]
                if length != want or (want != 8 and (addr | offset) % 16384):
                    raise ValueError(f'Invalid reserved slot {k}')
                f.seek(offset)
                while length:
                    chunk = f.read(min(1<<20, length))
                    if not chunk or chunk.count(0) != len(chunk):
                        raise ValueError(f'Nonempty or truncated slot {k}')
                    length -= len(chunk)


def freeze(app, out, source):
    exe = app/'DmIOS'
    verify_executable(exe)
    info = plistlib.loads((app/'Info.plist').read_bytes())
    if (info['CFBundleExecutable'] != 'DmIOS' or info['DMTitleID'] != TID or
            info['MinimumOSVersion'] != '16.1' or (app/'Frameworks').exists() and any((app/'Frameworks').iterdir())):
        raise ValueError('Unexpected player bundle')
    info['CFBundleDevelopmentRegion'] = 'ru'
    info['CFBundleLocalizations'] = ['ru']
    info['NSBluetoothAlwaysUsageDescription'] = 'Для подключения игрового контроллера.'
    info['NSLocalNetworkUsageDescription'] = 'Для игры по локальной сети.'
    info['NSPhotoLibraryAddUsageDescription'] = 'Для сохранения снимков экрана и видеозаписей.'
    out.mkdir(parents=True, exist_ok=True)
    (out/'Player.plist').write_bytes(plistlib.dumps(info))
    with exe.open('rb') as src, (out/'player.z').open('wb') as dst:
        encoder = zlib.compressobj(3)
        while chunk := src.read(1<<20):
            dst.write(encoder.compress(chunk))
        dst.write(encoder.flush())
    shutil.copyfile(source/'LICENSE', out/'LICENSE.txt')
    for name in ('launcher.json','env.txt'):
        if (app/'dm'/name).is_file():
            shutil.copyfile(app/'dm'/name, out/name)
    (out/'size.txt').write_text(str(exe.stat().st_size))
    print(f"Classic iOS 16.1 arm64 verified for {TID}, {exe.stat().st_size} bytes")


if __name__ == '__main__':
    freeze(*map(Path, sys.argv[1:]))
