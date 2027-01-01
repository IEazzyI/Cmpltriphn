// deko3d DKSH layout (DkshHeader and 64-byte DkshProgramHeader).
// Translate loose Maxwell programs into the splitter's existing stage records.
// Only self-contained single-program modules: multi-program code and CB1 need
// separate binding information. Never treat those bytes as instructions.
use crate::{ctl::{self, St}, scan_types::Shader};

fn word(bytes: &[u8], offset: usize) -> Option<u32> {
    Some(u32::from_le_bytes(bytes.get(offset..offset+4)?.try_into().ok()?))
}

fn put(bytes: &mut [u8], offset: usize, value: u32) {
    bytes[offset..offset+4].copy_from_slice(&value.to_le_bytes());
}

pub fn decode(raw: &[u8], label: &str) -> Option<Vec<Shader>> {
    if raw.get(..4)? != b"DKSH" || word(raw, 4)? != 24 || word(raw, 20)? != 1 { return None; }
    let control = word(raw, 8)? as usize;
    let len = word(raw, 12)? as usize;
    let offset = word(raw, 16)? as usize;
    if control % 256 != 0 || len == 0 || len % 256 != 0 || control.checked_add(len)? != raw.len()
        || offset < 24 || offset % 4 != 0 || offset.checked_add(64)? > control { return None; }
    let p = raw.get(offset..offset+64)?;
    let stage = *[St::Vs, St::Ps, St::Gs, St::Hs, St::Ds, St::Cs].get(word(p, 0)? as usize)?;
    let entry = word(p, 4)? as usize;
    if entry % 8 != 0 || entry >= len || word(p, 16)? != 0 || !(1..=255).contains(&word(p, 8)?) { return None; }
    let instructions = raw.get(control+entry..)?;
    if instructions.len() < 32 { return None; }
    let mut ctl = vec![0u8; 0x880];
    ctl[..4].copy_from_slice(&ctl::CTL_MAGIC);
    put(&mut ctl, 0x20, 0x880);
    let code = if stage == St::Cs {
        let (x,y,z) = (word(p,24)?, word(p,28)?, word(p,32)?);
        if !(1..=1024).contains(&x.checked_mul(y)?.checked_mul(z)?) || z > 64 || word(p,36)? > 49152 { return None; }
        ctl[0x748..0x758].copy_from_slice(&p[24..40]);
        instructions.to_vec()
    } else {
        if instructions.len() < 0x70 || (stage == St::Vs && word(p, 24)? != 0) { return None; }
        // deko3d's graphics entry points at the SPH, NVN stores it at +0x30.
        let mut code = vec![0u8; 0x30];
        code[..4].copy_from_slice(&ctl::GFX_MAGIC);
        code.extend_from_slice(instructions);
        if ctl::sph_stage(&code) != Some(stage) { return None; }
        code
    };
    put(&mut ctl, 0x704, u32::try_from(code.len()).ok()?);
    if ctl::check(stage, &ctl, &code).ok()?.is_some() { return None; }
    Some(vec![Shader::new(format!("/{label}#DKSH"), stage, &ctl, &code)])
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn forge_compute_graphics_and_malformed() {
        let mut raw = vec![0u8; 256 + 5120];
        raw[..4].copy_from_slice(b"DKSH");
        for (o,n) in [(4,24),(8,256),(12,5120),(16,24),(20,1),(24,5),(32,19),
                      (48,32),(52,32),(56,1),(60,4096)] { put(&mut raw,o,n); }
        let shader = decode(&raw,"test.dksh").unwrap().remove(0);
        assert_eq!(ctl::compute_facts(&shader.ctl).unwrap(), ([32,32,1],4096));
        assert_eq!(shader.code.len(),5120);
        put(&mut raw, 56, 2);
        assert!(decode(&raw,"bad").is_none());
        put(&mut raw,24,1);
        put(&mut raw,256,5 << 10);
        assert_eq!(decode(&raw,"gfx").unwrap()[0].st, St::Ps);
        put(&mut raw,40,256);
        assert!(decode(&raw,"cb").is_none());
        for n in 0..raw.len() { assert!(decode(&raw[..n],"short").is_none()); }
    }
}
