"""Prepare the pinned Classic player. No console files or game input."""
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
TID = '0100535012974000'
# Reserved pages compress down to a few hundred KB. Their addresses stay fixed.
SLOTS = {'main': (128, 48), 'sdk': (40, 16)}


def once(text, old, new):
    if text.count(old) != 1:
        raise ValueError(f'Classic source changed at {old!r}')
    return text.replace(old, new)


def patch_vk(text):
    anchor = 'static id<MTLLibrary> g_lib;'
    text = once(text, anchor, anchor + '\n' + (HERE / 'source.inc').read_text())
    text = once(text, '    snprintf(p, sizeof p, "%s/vk/vk_shaders.metallib", d);',
                '    if (getenv("DM_MSL_DIR")) return; // source-only Classic player\n'
                '    snprintf(p, sizeof p, "%s/vk/vk_shaders.metallib", d);')
    text = once(text, 'm->si && g_lib && !forwarding', 'm->si && !forwarding')
    for suffix in ('', '_d', '_vp'):
        name = '[NSString stringWithFormat:@"vk_%s' + suffix + '", m->key]'
        text = once(text, '[g_lib newFunctionWithName:' + name + ']', 'nx_function(' + name + ')')
    return once(text, '[g_lib newFunctionWithName:fn.name constantValues:',
                '[nx_classic_library(fn.name) newFunctionWithName:fn.name constantValues:')


def assembly():
    for name, (x, w) in SLOTS.items():
        for seg, sect, size, align in [('__TEXT', '__dm'+name+'img', x<<20, 14),
                                       ('__DM'+name+'W', '__img', w<<20, 14),
                                       ('__DATA_CONST', '__dm'+name+'plen', 8, 3)]:
            yield f'.section {seg},{sect},regular,no_dead_strip\n.p2align {align}\n.space {size}\n'


def patch_loader(dm):
    # Reuse the pinned host's locked lookup, including forced SDK bindings.
    host = dm / 'host'
    legacy = host / 'loader_legacy.inc'
    modern = (host / 'loader.c').read_text()
    start = modern.index('void *guest_lookup_symbol(const char *name) {')
    routine = modern[start:modern.index('\n}', start)+2]
    anchor = 'static void force_check(void) {'
    legacy.write_text(once(legacy.read_text(), anchor, routine + '\n' + anchor))


def prepare(root):
    dm = root / 'dm'
    profile = (dm / 'games' / TID / 'game.tsv').read_text()
    if 'modules\tmain sdk\n' not in profile or 'build\tv589824\t' not in profile:
        raise ValueError('Wrong Classic game profile')
    patch_loader(dm)
    vk = dm / 'gfx/vk/legacy/hle_vk_legacy.inc'
    vk.write_text(patch_vk(vk.read_text()))
    gen = dm / 'ios/Gen'
    gen.mkdir(exist_ok=True)
    (gen / 'embed.S').write_text(''.join(assembly()))
    (gen / 'dm').mkdir(exist_ok=True)
    (gen / 'Assets.xcassets').mkdir(exist_ok=True)
    (gen / 'Assets.xcassets/Contents.json').write_text('{"info":{"author":"xcode","version":1}}')


if __name__ == '__main__':
    prepare(Path(sys.argv[1]))
