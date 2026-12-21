"""Build an independent classic player with the pinned nxnative fork."""
import argparse
from pathlib import Path
import os
import platform
import plistlib
import re
import subprocess
import sys
import tempfile
import zipfile

REV = "2e72ad2ad02848d399e5f3789f0da551711fbb40"
URL = "https://github.com/widmonstertony/nxnative.git"


def plan(preset):
    match = re.fullmatch(r"nx1-(1[1-9])-(1[1-9])-(16|17|18|26|27)-(16|17|18|26|27)", preset)
    if not match:
        raise ValueError("Неверный код профиля NXForgeGG")
    a, b, x, y = map(int, match.groups())
    if min(x, y) not in (16, 17):
        raise ValueError("Для Classic выбери нижнюю границу iOS 16.1 или 17")
    return (16, 1) if min(x, y) == 16 else (17, 0)


def verify(ipa, limit):
    with zipfile.ZipFile(ipa) as z:
        infos = [n for n in z.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info.plist", n)]
        if len(infos) != 1:
            raise ValueError("Не найден единственный плеер")
        info = plistlib.loads(z.read(infos[0]))
        version = tuple(map(int, info["MinimumOSVersion"].split(".")))
        if (version + (0,))[:2] != limit:
            raise ValueError("Версия плеера не соответствует профилю")
        exe = infos[0].rsplit("/", 1)[0] + "/" + info["CFBundleExecutable"]
        if not z.getinfo(exe).file_size:
            raise ValueError("Нет исполняемого файла")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("preset")
    p.add_argument("game", type=Path)
    p.add_argument("--keys", type=Path)
    p.add_argument("--output", type=Path, default=Path("Classic.ipa"))
    args = p.parse_args()
    limit = plan(args.preset)
    if platform.system() != "Darwin" or platform.machine() != "arm64" or sys.version_info < (3,12):
        p.error("Требуется Mac на Apple Silicon и Python 3.12+")
    game = args.game.resolve(strict=True)
    out = args.output.absolute()
    if not game.is_dir() or out.exists() or out.suffix.lower() != ".ipa":
        p.error("Укажи папку игры и новое имя IPA")
    keys = ["-k", str(args.keys.resolve(strict=True))] if args.keys else []
    with tempfile.TemporaryDirectory(dir=out.parent, prefix=".nxclassic-") as td:
        root = Path(td)
        src = root / "nxnative"
        subprocess.run(["git", "init", "-q", str(src)], check=True)
        subprocess.run(["git", "fetch", "--depth=1", URL, REV], cwd=src, check=True)
        subprocess.run(["git", "checkout", "--detach", REV], cwd=src, check=True)
        env = {k:v for k,v in os.environ.items() if not k.startswith(("DM_", "IBUILDER_")) and k not in ("WORK_DIR","BUILD_ROOT","IPHONEOS_DEPLOYMENT_TARGET")}
        env.update(DM_IOS_RENDERER="legacy", DM_LEGACY_TARGET="a10x", DM_IOS_DEPLOYMENT_TARGET="%d.%d" % limit)
        ipa = root / "Classic.ipa"
        subprocess.run([sys.executable, "scripts/build_ipa_from_nsp.py", str(game),
                        *keys, "--gpu", "none", "--build-root", str(root / "work"),
                        "-o", str(ipa)], cwd=src, env=env, check=True)
        verify(ipa, limit)
        os.link(ipa, out)
        print("IPA создан. Запуск на устройстве не проверен.", out)


if __name__ == "__main__":
    main()
