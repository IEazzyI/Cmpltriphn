// Exported IPAs may restore the original profile alongside logs from older
// installs. A prior boot is not evidence that the current layout fits libnx.
use crate::ctx::Ctx;
use crate::tsv::table_int;
use crate::util::{read_text, write_atomic, round_up};
use std::{io::Read, path::{Path, PathBuf}};

fn compiled_port(h: &[u8; 128]) -> bool {
    &h[16..20] == b"NRO0" && h[4..8] == 96u32.to_le_bytes() && &h[96..100] == b"MOD0"
}

fn resized(text: &str, largest: i128) -> Option<(String,i128)> {
    let reserve = table_int(text, "mem_reserve", 0);
    let alias = table_int(text, "mem_alias", 0);
    let stack = table_int(text, "mem_stack", 0x1000_0000);
    let pool = match table_int(text, "app_pool", 0) {
        0 => crate::profile::APP_POOL_DEFAULT,
        n => n,
    };
    let gib = 1i128 << 30;
    if !(1..=8*gib).contains(&pool) || !(1..=64*gib).contains(&alias)
        || !(1..=4*gib).contains(&stack) || reserve <= 0 { return None; }
    let need = 0x1000_0000 + stack + alias + round_up(pool, 0x800_0000);
    if reserve >= need || largest < need + 8*gib { return None; }
    let mut out = String::new();
    let mut changed = false;
    for line in text.split_inclusive('\n') {
        if let Some(rest) = line.strip_prefix("mem_reserve\t") {
            if changed { return None; }
            changed = true;
            let end = rest.find(['#','\r','\n']).unwrap_or(rest.len());
            out.push_str(&format!("mem_reserve\t{need:#x}"));
            if rest[end..].starts_with('#') { out.push(' '); }
            out.push_str(&rest[end..]);
        } else {
            out.push_str(line);
        }
    }
    changed.then_some((out,need))
}

pub fn ensure(ctx: &Ctx) {
    let extract = ctx.cfg.get("extract_out").map(PathBuf::from).unwrap_or_else(|| ctx.docs.extract());
    let mut h = [0u8;128];
    if std::fs::File::open(extract.join("flat/main.patched.bin"))
        .and_then(|mut f| f.read_exact(&mut h)).is_err() || !compiled_port(&h) { return; }
    let path = Path::new(ctx.cfg.get_or("profile", ""));
    let Ok(text) = read_text(path) else { return; };
    let largest = ctx.mem.address_space().map(|a| a.largest as i128).unwrap_or(0);
    let reserve = table_int(&text, "mem_reserve", 0);
    let alias = table_int(&text, "mem_alias", 0);
    let pool = table_int(&text, "app_pool", crate::profile::APP_POOL_DEFAULT);
    let stack = table_int(&text, "mem_stack", 0x1000_0000);
    ctx.log(&format!(
        "libnx: heap diagnostics reserve={reserve:#x} alias={alias:#x} pool={pool:#x} stack={stack:#x} largest_va={largest:#x}"
    ));
    if let Some((out,need)) = resized(&text,largest) {
        match write_atomic(path, out.as_bytes()) {
            Ok(_) => ctx.log(&format!("libnx: restored heap capacity before boot, mem_reserve={need:#x}")),
            Err(e) => ctx.log(&format!("libnx: [RED] memory profile update failed: {e}")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn forge_heap_reexport() {
        let old = "mem_reserve\t0x40000000\nmem_stack\t0x10000000\nmem_alias\t0x10000000\napp_pool\t0xcd500000\n# heap check\n";
        let (new, n) = resized(old,64<<30).unwrap();
        assert_eq!(n,0x100000000);
        assert_eq!(new,old.replacen("0x40000000","0x100000000",1));
        assert!(n - 0x30000000 >= 0xc6e00000);
        assert!(resized(&new,64<<30).is_none());
        assert!(resized(&old.replace("0x40000000","0x128000000"),64<<30).is_none());
        assert!(resized(old,5<<30).is_none());
        assert!(resized(&old.repeat(2),64<<30).is_none());
        let mut h = [0u8;128];
        h[16..20].copy_from_slice(b"NRO0");
        h[4..8].copy_from_slice(&96u32.to_le_bytes());
        h[96..100].copy_from_slice(b"MOD0");
        assert!(compiled_port(&h));
        h[0..4].copy_from_slice(b"NSO0");
        h[16..20].fill(0);
        assert!(!compiled_port(&h));
    }
}
