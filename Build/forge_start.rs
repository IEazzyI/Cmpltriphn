// Startup ABI for standalone, self-relocating libnx modules. The host loads
// SDK programs through a series of exports. libnx owns that initialization
// itself: give it the main thread handle and enter its CRT exactly once.
use crate::{Fail, Res, rewriter::Rw};
use ibuilder_a64::asm;

fn word(b: &[u8], off: usize) -> u32 {
    u32::from_le_bytes(b[off..off+4].try_into().unwrap())
}

fn adr_target(op: u32, pc: usize, reg: u32) -> Option<usize> {
    if op & 0x9f00_001f != 0x1000_0000 | reg { return None; }
    let imm = (((op >> 5) & 0x7ffff) << 2) | ((op >> 29) & 3);
    let delta = ((imm << 11) as i32 >> 11) as i64;
    usize::try_from(pc as i64 + delta).ok()
}

pub fn detect(name: &str, file: &[u8], b: &[u8]) -> Res<bool> {
    if name != "main" || file.get(16..20) != Some(b"NRO0") || file.starts_with(b"NSO0") {
        return Ok(false);
    }
    let unsupported = || Fail::new("У этого NRO неизвестный способ запуска. Нужен самостоятельный порт libnx с точкой входа и MOD0.");
    if b.len() < 0x90 { return Err(unsupported()); }
    let m = word(b, 4) as usize;
    let text = word(b, 0x24) as usize;
    if m < 128 || m % 4 != 0 || m + 32 > b.len() || &b[m..m+4] != b"MOD0" || text > b.len() {
        return Err(unsupported());
    }
    // Don't touch an SDK-style main. Require the standard libnx start branch
    // and its PC-relative references to the original image and original MOD0.
    if &b[8..16] != b"HOMEBREW" && &b[m+28..m+32] != b"LNY0" { return Ok(false); }
    if word(b,0) != 0x1400_0020 || text < 0x90 { return Err(unsupported()); }
    let start = (128..text.min(256)-11).step_by(4).any(|pc| {
        adr_target(word(b,pc), pc, 0) == Some(0)
        && adr_target(word(b,pc+4), pc+4, 1) == Some(m)
        && word(b,pc+8) >> 26 == 0b100101
    });
    let dyn_off = (m as i64) + (word(b,m+4) as i32 as i64);
    if !start || dyn_off < 128 || dyn_off % 8 != 0 || dyn_off as usize + 16 > b.len() {
        return Err(unsupported());
    }
    Ok(true)
}

const EXPORTS: [&str; 9] = [
    "_init_libc0", "nnosInitialize", "_init_libc1", "nninitInitializeSdkModule",
    "_ZN2nn2os11SetHostArgcEi", "_ZN2nn2os11SetHostArgvEPPc", "nninitStartup", "_init_libc2", "nnMain"
];

// The rewriter has already consumed the NRO-specific DSO and segment fields
// at 0x60..0x80. Use that space in the compiled copy for the host's MOD0.
// Its dynamic section exposes only the startup ABI. The CRT addresses the
// original MOD0 via ADR, so RELA/RELR and constructors run once, in libnx.
const HOST_MOD: usize = 0x60;
fn emit(b: &mut [u8], area: &mut Vec<u8>, start: i64, storage: i64, bridge: i64) -> Res<()> {
    let orig = word(b,4) as usize;
    if orig < 128 || orig + 28 > b.len() || storage < 240 || storage & 7 != 0 {
        return Err(Fail::new("libnx: invalid module layout"));
    }
    let at = |buf: &Vec<u8>| start + buf.len() as i64;
    let ret = at(area);
    let init = ret + 4;
    let main = init + 12;
    let slot = ((storage & 4095) / 8) as u32;
    // libnx's envSetup(ctx, main_thread, saved_lr) treats NULL x0 as an NSO
    // launch, skipping the Homebrew ABI and claiming every SVC is available.
    // Give a real, writable HBABI config in guest BSS: MainThreadHandle and
    // the zero-initialized EndOfList. Do not write into sealed code pages.
    // ConfigEntry = { u32 Key, u32 Flags, u64 Value[2] } (24 bytes).
    let config = ((storage - 192) - 48) & !7;
    if config < 128 { return Err(Fail::new("libnx: insufficient guest BSS for HBABI")); }
    const RET: u32 = 0xd65f_03c0;
    for ins in [RET, asm::adrp(9,init,storage)?, asm::strx(0,9,slot), RET,
                asm::adrp(9,main,storage)?, asm::ldrx(1,9,slot),
                asm::adrp(0,main+8,config)?,
                asm::addi(0,0,(config & 4095) as u32,0),
                0xd280_002a, // movz x10, #1 (EntryType_MainThreadHandle)
                asm::strx(10,0,0), asm::strx(1,0,1), // STR X scaled by 8
                asm::strx(31,0,2), asm::strx(31,0,3),
                asm::strx(31,0,4), asm::strx(31,0,5),
                0x9280_0001, // movn x1, #0: NRO HBABI requires x1 = UINT64_MAX
                asm::adrp(11,main+48,bridge)?,
                asm::ldrx(12,11,((bridge & 4095)/8) as u32),
                asm::strx(31,11,((bridge & 4095)/8) as u32),
                asm::strx(12,0,23), // config + 48 + offsetof(State,io)
                asm::b(main+64,0)?] {
        area.extend_from_slice(&ins.to_le_bytes());
    }
    while area.len() % 8 != 0 { area.push(0); }
    let dyn_addr = at(area);
    let sym = dyn_addr + 48;
    let strings = sym + ((EXPORTS.len()+1)*24) as i64;
    for x in [6i64, sym, 5, strings, 0, 0] { area.extend_from_slice(&x.to_le_bytes()); }
    area.extend_from_slice(&[0;24]);
    let mut names = vec![0u8];
    for name in EXPORTS {
        let value = match name { "nnosInitialize" => init, "nnMain" => main, _ => ret };
        area.extend_from_slice(&(names.len() as u32).to_le_bytes());
        area.extend_from_slice(&[0x12,0,1,0]);
        area.extend_from_slice(&value.to_le_bytes());
        area.extend_from_slice(&0u64.to_le_bytes());
        names.extend_from_slice(name.as_bytes());
        names.push(0);
    }
    area.extend_from_slice(&names);
    while area.len() % 8 != 0 { area.push(0); }
    let mut header = [0u8;32];
    header[..4].copy_from_slice(b"MOD0");
    for (i, addr) in [(4,dyn_addr),(8, config),(12,storage+8)] {
        let relative = i32::try_from(addr - HOST_MOD as i64).map_err(|_| Fail::new("libnx: module too large"))?;
        header[i..i+4].copy_from_slice(&relative.to_le_bytes());
    }
    b[HOST_MOD..HOST_MOD+32].copy_from_slice(&header);
    b[4..8].copy_from_slice(&(HOST_MOD as u32).to_le_bytes());
    Ok(())
}

pub fn link(rw: &mut Rw<'_>) -> Res<()> {
    let slot = (rw.data_end-8) & !7;
    let bridge = rw.data_end - rw.bss - 8;
    let relative = u32::try_from(bridge - ((rw.text_end+16383)&!16383))
        .map_err(|_| Fail::new("NRO bridge outside writable image"))?;
    emit(&mut rw.img.b, &mut rw.patch_front, rw.patch_off, slot, bridge)?;
    rw.img.b[0x58..0x5c].copy_from_slice(b"FGIO");
    rw.img.b[0x5c..0x60].copy_from_slice(&relative.to_le_bytes());
    rw.say("NXForgeGG: libnx CRT startup with writable HBABI config, SM/CMIF sessions and guest-owned relocation");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn sample() -> Vec<u8> {
        let mut b = vec![0;4096];
        b[8..16].copy_from_slice(b"HOMEBREW");
        b[16..20].copy_from_slice(b"NRO0");
        b[256..260].copy_from_slice(b"MOD0");
        for (p,w) in [(0,0x14000020u32),(4,256),(36,4096),(260,256),
                      (128,0x10fffc00),(132,0x100003e1),(136,0x94000010)] {
            b[p..p+4].copy_from_slice(&w.to_le_bytes());
        }
        b
    }
    #[test]
    fn forge_libnx_host_exports_and_original_start() {
        let orig = sample();
        assert!(detect("main",&orig,&orig).unwrap());
        assert!(!detect("plugin",&orig,&orig).unwrap());
        let mut broken = orig.clone();
        broken[132] = 0;
        assert!(detect("main",&broken,&broken).is_err());
        for off in [-0x2000000i64,0x80000] {
            let mut b = orig.clone();
            let mut area = vec![0u8;12];
            emit(&mut b,&mut area,off,0x4228,0x3000).unwrap();
            assert_eq!(&b[128..],&orig[128..]);
            assert_eq!(word(&b,4),96);
            let d = (word(&b,100) as i32 as i64 + 96 - off) as usize;
            let address = |i| i64::from_le_bytes(area[i..i+8].try_into().unwrap()) - off;
            let syms = address(d+8) as usize;
            let names = address(d+24) as usize;
            assert_eq!(names-syms,240);
            for (i,name) in EXPORTS.iter().enumerate() {
                let a = syms + (i+1)*24;
                let k = names + word(&area,a) as usize;
                assert_eq!(&area[k..k+name.len()], name.as_bytes());
                if *name == "nnMain" {
                    let branch = address(a+8) as usize + 64;
                    let delta = ((word(&area,branch)<<6) as i32 >> 4) as i64;
                    assert_eq!(off+branch as i64+delta,0);
                    // nnMain passes a real HBABI pointer (not x0=NULL),
                    // initializes MainThreadHandle and enters the NRO CRT.
                    let start = branch - 64;
                    assert_eq!(word(&area,start+60),0xf900_5c0c);
                    assert_eq!(word(&area,start+16),0xd280_002a);
                    assert_eq!(word(&area,start+20),asm::strx(10,0,0));
                    assert_eq!(word(&area,start+24),0xf900_0401); // str x1,[x0,#8]
                    for i in 2..6 { assert_eq!(word(&area,start+20+i*4),0xf900_001f | ((i as u32)<<10)); }
                    assert_eq!(word(&area,start+44),0x9280_0001);
                    let slot = (0x4228i64 & !7) - 192 - 48;
                    assert_eq!(word(&area,start+8),asm::adrp(0, off+start as i64+8,slot).unwrap());
                    assert_eq!(word(&area,start+12),asm::addi(0,0,(slot & 4095) as u32,0));
                }
            }
        }
    }
}

// The C handler has no external references, floating-point operations or
// platform calls. Keep one copy per reachable patch area. Guest code can
// reach either area on a large NRO, but they share one session table.
const SM: &[u8] = include_bytes!("forge_sm.bin");
// The app adapter may use SIMD even though the guest-side dispatcher
// does not. SVC preserves all guest vector registers across that call.
const FRAME: i64 = 176 + 32 * 16;
fn vector_pair(i: u32, load: bool) -> u32 {
    let opcode = if load { 0xad40_0000 } else { 0xad00_0000 };
    opcode | ((11+i)<<15) | ((i+1)<<10) | (31<<5) | i
}
#[test]
fn forge_libnx_simd_frame() {
    assert_eq!(vector_pair(0,false),0xad05_87e0);
    assert_eq!(vector_pair(30,true),0xad54_fffe);
    assert_eq!(FRAME,688);
}
pub const EXTRA_BSS: i64 = 272;
fn restore(rw: &mut Rw<'_>) {
    for i in (0..32u32).step_by(2) { rw.emit(vector_pair(i,true)); }
    rw.emit(asm::ldrx(9, 31, 20));
    rw.emit(0xd51b_4209); // msr nzcv, x9
    for i in (0..18u32).step_by(2) {
        rw.emit(asm::ldp(i, i+1, 31, i as i64 * 8));
    }
    rw.emit(asm::ldp(29, 30, 31, 144));
    rw.emit(asm::addi(31, 31, FRAME as u32, 0));
}

pub fn ipc_site(rw: &mut Rw<'_>, svc: u32, resume: i64) -> Res<i64> {
    let side = rw.in_back as usize;
    let handler = match rw.forge_ipc[side] {
        Some(pc) => pc,
        None => {
            let pc = rw.here();
            for w in SM.chunks_exact(4) {
                rw.emit(u32::from_le_bytes(w.try_into().unwrap()));
            }
            rw.forge_ipc[side] = Some(pc);
            pc
        }
    };
    // Mixed WaitSynchronization needs an ordinary callable host gate.
    // The handler receives its address in the unused last frame word.
    let wait = rw.here();
    if svc == 0x18 {
        rw.emit(asm::stp_pre(29,30,31,-16));
        rw.emit_gate_call()?;
        rw.emit(asm::blr(30));
        let ret = rw.here();
        rw.emit(asm::ldp_post(29,30,31,16));
        rw.emit(0xd65f_03c0);
        rw.gates.push(crate::rewriter::Gate { ret, kind:"svc", arg:0x18, orig:resume-4 });
    }
    let start = rw.here();
    rw.emit(asm::subi(31, 31, FRAME as u32, 0));
    for i in (0..18u32).step_by(2) {
        rw.emit(asm::stp(i, i+1, 31, i as i64 * 8));
    }
    rw.emit(asm::stp(29, 30, 31, 144));
    for i in (0..32u32).step_by(2) { rw.emit(vector_pair(i,false)); }
    rw.emit(0xd53b_4209); // mrs x9, nzcv
    rw.emit(asm::strx(9, 31, 20));
    if svc == 0x18 {
        rw.emit(asm::adrp(9,rw.here(),wait)?);
        rw.emit(asm::addi(9,9,(wait & 4095) as u32,0));
        rw.emit(asm::strx(9,31,21));
    }
    rw.emit(asm::addi(0, 31, 0, 0)); // register frame
    rw.emit(asm::mrs_tpidrro(1));
    rw.emit_slot_addr(1, 9, crate::rewriter::KEY_KTLR)?;
    rw.emit(asm::ldrx(1, 1, 0)); // libnx armGetTls(): guest TPIDRRO_EL0
    let state = ((rw.data_end - 8) & !7) - 192;
    rw.emit(asm::adrp(2, rw.here(), state)?);
    rw.emit(asm::addi(2, 2, (state & 4095) as u32, 0));
    rw.emit(0x5280_0003 | (svc << 5)); // movz w3, svc
    rw.emit(asm::adrp(4, rw.here(), 0)?);
    rw.emit(asm::bl(rw.here(), handler)?);
    // Return nonzero for a handled operation. Otherwise restore the complete
    // original call and fall through to the existing host gate.
    let branch = rw.here();
    rw.emit(0);
    restore(rw);
    rw.emit_bx(resume)?;
    let fallback = rw.here();
    let cbz = asm::cbnzw(0, branch, fallback)? ^ 0x0100_0000;
    let pos = (branch - rw.patch_base()) as usize;
    let area = if rw.in_back { &mut rw.patch_back } else { &mut rw.patch_front };
    area[pos..pos+4].copy_from_slice(&cbz.to_le_bytes());
    restore(rw);
    Ok(start)
}
