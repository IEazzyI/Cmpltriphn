//! A successful split with zero shaders is different from a missing pack.
use super::{Error, Result};
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

const ZERO: &str = "the split found 0 shaders in RomFS.img and main";
const LIMIT: u64 = 64 * 1024;

// Match ibuilder-pipeline::shaders::file_fingerprint without linking the
// whole compiler into ibuilder-export. Read at most 8 MiB per input.
fn fingerprint(path: &Path) -> std::io::Result<String> {
    let mut f = File::open(path)?;
    let len = f.metadata()?.len();
    let mut hash = Sha256::new();
    const BLOCK: u64 = 4 << 20;
    let mut buf = [0u8; 32768];
    for offset in [0, BLOCK.max(len.saturating_sub(BLOCK))] {
        if offset >= len { break; }
        f.seek(SeekFrom::Start(offset))?;
        let mut left = BLOCK.min(len - offset);
        while left > 0 {
            let n = left.min(buf.len() as u64) as usize;
            f.read_exact(&mut buf[..n])?;
            hash.update(&buf[..n]);
            left -= n as u64;
        }
    }
    let digest = hash.finalize();
    let prefix = u64::from_be_bytes(digest[..8].try_into().unwrap());
    Ok(format!("{len}:{prefix:016x}"))
}

// Even a sparse DMROMFS2 stores its file names locally. Look only at
// small root tables, never at the source container or its data extents.
fn forwarder_index(path: &Path) -> Option<bool> {
    let mut f = File::open(path).ok()?;
    let mut head = [0u8; 32];
    f.read_exact(&mut head).ok()?;
    if &head[..8] != b"DMROMFS1" && &head[..8] != b"DMROMFS2" { return None; }
    let word = |b: &[u8]| u64::from_le_bytes(b[..8].try_into().unwrap());
    let offset = word(&head[8..]);
    let size = word(&head[16..]);
    let count = word(&head[24..]);
    if offset < 32 || size > LIMIT || count < 3 || count > size / 24 { return None; }
    f.seek(SeekFrom::Start(offset)).ok()?;
    let mut table = vec![0; size as usize];
    f.read_exact(&mut table).ok()?;
    let children = word(&table[8..]);
    if table[22] != 0 || word(&table) != 1 || children >= count { return None; }
    let pool = &table[count as usize * 24..];
    let mut next = false;
    let mut argv = false;
    for row in table.chunks_exact(24).skip(1).take(children as usize) {
        if row[22] != 1 || row[23] != 0 || word(&row[8..]) > 4096 { continue; }
        let start = u32::from_le_bytes(row[16..20].try_into().ok()?) as usize;
        let len = u16::from_le_bytes(row[20..22].try_into().ok()?) as usize;
        let name = pool.get(start..start.checked_add(len)?)?;
        next |= name.eq_ignore_ascii_case(b"nextNroPath");
        argv |= name.eq_ignore_ascii_case(b"nextArgv");
    }
    Some(next && argv)
}

pub(super) fn inspect(docs: &Path, tid: &str, pack: &Path) -> Result<Option<Vec<u8>>> {
    let romfs = docs.join("extract/RomFS.img");
    if forwarder_index(&romfs) == Some(true) {
        return Err(Error::Unsupported(
            "В RomFS найдены nextNroPath и nextArgv. Этот ярлык запускает отдельный NRO. В «Выбрать игру» открой сам .nro или папку с ним и ресурсами.".into()
        ));
    }
    // A real library always takes precedence over a leftover marker.
    if pack.is_dir() && fs::read_dir(pack)?.next().transpose()?.is_some() {
        return Ok(None);
    }
    let missing = || Error::Missing(
        "Нет библиотеки шейдеров и подтверждения, что сборка нашла 0 шейдеров. Проверь профиль графики, пересобери игру и посмотри этап 3 в журнале.".into()
    );
    if !["classic_v1", "bindless_v1"].iter()
        .any(|cache| pack == docs.join("shaders").join(cache).join(tid)) {
        return Err(missing());
    }
    let marker = pack.with_extension("none");
    let md = fs::symlink_metadata(&marker).map_err(|_| missing())?;
    if !md.is_file() || md.len() > LIMIT { return Err(missing()); }
    let mut text = String::new();
    File::open(marker)?.take(LIMIT + 1).read_to_string(&mut text).map_err(|_| missing())?;
    if text.len() as u64 > LIMIT || text.lines().next() != Some(ZERO)
        || !text.lines().any(|s| s.starts_with("split ") && s.len() > 6) {
        return Err(missing());
    }
    let main = docs.join("extract/ExeFS/main");
    for (prefix, input) in [("romfs_fp ", romfs), ("main_fp ", main)] {
        // The app can discard the original executable after rewriting it.
        if prefix == "main_fp " && !input.try_exists()? { continue; }
        let expected = text.lines().find_map(|s| s.strip_prefix(prefix)).ok_or_else(missing)?;
        if fingerprint(&input).as_deref().ok() != Some(expected) {
            return Err(Error::Stale("Файлы игры изменились после проверки шейдеров. Пересобери игру перед экспортом.".into()));
        }
    }
    Ok(Some(text.into_bytes()))
}

#[cfg(test)]
mod tests {
    use super::*;
    const ID: &str = "05F015707B4D8000";
    fn temp(case: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("nx-shader-{case}-{}", std::process::id()));
        fs::create_dir_all(dir.join("extract/ExeFS")).unwrap();
        dir
    }
    #[test]
    fn marker_is_scoped_and_bound_to_the_build() {
        let docs = temp("none");
        let pack = docs.join("shaders/classic_v1").join(ID);
        fs::create_dir_all(&pack).unwrap();
        let image = docs.join("extract/RomFS.img");
        fs::write(&image, b"abc").unwrap();
        assert_eq!(fingerprint(&image).unwrap(), "3:ba7816bf8f01cfea");
        assert!(inspect(&docs, ID, &pack).is_err());
        let path = pack.with_extension("none");
        fs::write(&path, b"unrelated").unwrap();
        assert!(inspect(&docs, ID, &pack).is_err());
        let marker = format!("{ZERO}\ndlc -\nsplit v1\nromfs_fp 3:ba7816bf8f01cfea\nmain_fp 3:ba7816bf8f01cfea\n");
        fs::write(&path, &marker).unwrap();
        assert_eq!(inspect(&docs, ID, &pack).unwrap().unwrap(), marker.as_bytes());
        assert!(inspect(&docs, "0100000000000000", &pack).is_err());
        let main = docs.join("extract/ExeFS/main");
        fs::write(&main, b"new").unwrap();
        assert!(matches!(inspect(&docs, ID, &pack), Err(Error::Stale(_))));
        fs::write(main, b"abc").unwrap();
        fs::write(image, b"new").unwrap();
        assert!(matches!(inspect(&docs, ID, &pack), Err(Error::Stale(_))));
        fs::write(pack.join("pack.txt"), b"real").unwrap();
        assert!(inspect(&docs, ID, &pack).unwrap().is_none());
        fs::remove_dir_all(docs).unwrap();
    }

    #[test]
    fn detect_launcher_by_file_names_not_size() {
        let docs = temp("forwarder");
        let image = docs.join("extract/RomFS.img");
        let mut bytes = b"DMROMFS2".to_vec();
        for n in [32u64, 91, 3] { bytes.extend(n.to_le_bytes()); }
        for (a, b, off, len, kind) in [(1u64,2u64,0u32,0u16,0u8), (32,0,0,11,1), (32,0,11,8,1)] {
            bytes.extend(a.to_le_bytes());
            bytes.extend(b.to_le_bytes());
            bytes.extend(off.to_le_bytes());
            bytes.extend(len.to_le_bytes());
            bytes.extend([kind,0]);
        }
        bytes.extend(b"nextNroPathnextArgv");
        fs::write(&image, &bytes).unwrap();
        assert!(matches!(inspect(&docs, ID, &docs), Err(Error::Unsupported(_))));
        *bytes.last_mut().unwrap() = b'x';
        fs::write(&image, &bytes).unwrap();
        assert_eq!(forwarder_index(&image), Some(false));
        fs::write(&image, &bytes[..35]).unwrap();
        assert_eq!(forwarder_index(&image), None);
        fs::remove_dir_all(docs).unwrap();
    }
}
