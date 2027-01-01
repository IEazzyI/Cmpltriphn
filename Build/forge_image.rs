// DMSRC001 is an index, not the game's bytes. Reconstruct the exact indexed
// package, using Nup::copy_with for bounded reads and per-file verification.
use ibuilder_nup::{Nup, romfs, romfs_src};
use std::{fs, io::{Read, Seek, SeekFrom, Write}, path::Path, sync::atomic::{AtomicBool, Ordering}};

pub fn materialize(docs: &Path, sidecar: &Path, out: &Path, cancel: &AtomicBool,
                   report: &dyn Fn(u64, u64)) -> Result<u64, String> {
    let (source, segments) = romfs_src::read_sidecar_within(docs, sidecar).map_err(|e| e.to_string())?;
    let root = docs.canonicalize().map_err(|e| e.to_string())?;
    let src = Path::new(&source).canonicalize().map_err(|_| "Исходный NUP перемещён. Верни его в games или пересобери порт.")?;
    if !src.starts_with(&root) || !src.is_file() { return Err("Недопустимый путь к NUP.".into()); }
    let nup = Nup::open(&src).map_err(|e| e.to_string())?;
    let mut sparse = fs::File::open(docs.join("extract/RomFS.img")).map_err(|e| e.to_string())?;
    let mut header = [0; 32];
    sparse.read_exact(&mut header).map_err(|e| e.to_string())?;
    if &header[..8] != romfs_src::IMG_MAGIC_SOURCE { return Err("Ожидался индекс RomFS.".into()); }
    for package in &nup.packages {
        if cancel.load(Ordering::Relaxed) { return Err("Экспорт отменён.".into()); }
        if package.romfs == ibuilder_nup::NO_DIR || package.romfs as usize >= nup.dir_count() { continue; }
        let mut entries = romfs::entries(&nup, package.romfs);
        let end = romfs::assign_offsets(&nup, &mut entries).map_err(|e| e.to_string())?;
        let (full, index) = romfs::layout(&entries, end).map_err(|e| e.to_string())?;
        if header[8..] != full[8..] || end.checked_add(index.len() as u64) != Some(sparse.metadata().map_err(|e| e.to_string())?.len()) {
            continue;
        }
        let files = entries.iter().filter(|e| !e.is_dir);
        if files.clone().count() != segments.len() || !files.clone().zip(&segments).all(|(e,s)|
            e.a == s.img_off && e.b == s.len &&
            (e.b == 0 || nup.file_extent(e.node as usize) == (s.src_off, s.len, 0))) { continue; }
        sparse.seek(SeekFrom::Start(end)).map_err(|e| e.to_string())?;
        let mut scratch = [0; 16384];
        for chunk in index.chunks(scratch.len()) {
            sparse.read_exact(&mut scratch[..chunk.len()]).map_err(|e| e.to_string())?;
            if &scratch[..chunk.len()] != chunk { return Err("Файлы NUP изменились. Пересобери порт.".into()); }
        }
        let mut dst = fs::OpenOptions::new().write(true).create_new(true).open(out).map_err(|e| e.to_string())?;
        let run = (|| -> Result<u64,String> {
            dst.write_all(&full).map_err(|e| e.to_string())?;
            let mut done = 32u64;
            for e in files {
                if cancel.load(Ordering::Relaxed) { return Err("Экспорт отменён.".into()); }
                nup.copy_with(e.node as usize, &mut |b| dst.write_all(b), cancel,
                    &mut |len| { done += len; report(done, end); }).map_err(|e| e.to_string())?;
            }
            if done != end || cancel.load(Ordering::Relaxed) { return Err("Запись RomFS прервана.".into()); }
            dst.write_all(&index).and_then(|_| dst.sync_all()).map_err(|e| e.to_string())?;
            Ok(end + index.len() as u64)
        })();
        drop(dst);
        if run.is_err() { let _ = fs::remove_file(out); }
        return run;
    }
    Err("Индекс не совпадает с исходным NUP. Пересобери игру.".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::FileExt;

    #[test]
    fn forge_nup_to_full_image() {
        let Some(fixture) = std::env::var_os("FORGE_NUP_FIXTURE") else { return; };
        let root = std::env::temp_dir().join(format!("forge-nup-test-{}", std::process::id()));
        let extract = root.join("extract");
        fs::create_dir_all(&extract).unwrap();
        let src = root.join("test.nup");
        fs::copy(fixture, &src).unwrap();
        let nup = Nup::open(&src).unwrap();
        let mut entries = romfs::entries(&nup,nup.packages[0].romfs);
        let end = romfs::assign_offsets(&nup,&mut entries).unwrap();
        let (mut head,index) = romfs::layout(&entries,end).unwrap();
        head[..8].copy_from_slice(romfs_src::IMG_MAGIC_SOURCE);
        let sparse = fs::File::create(extract.join("RomFS.img")).unwrap();
        sparse.write_all_at(&head,0).unwrap();
        sparse.write_all_at(&index,end).unwrap();
        let segments: Vec<_> = entries.iter().filter(|e| !e.is_dir).map(|e|
            romfs_src::Segment { img_off:e.a, len:e.b, src_off:nup.file_extent(e.node as usize).0 }
        ).collect();
        let sidecar = extract.join("RomFS.img.src");
        romfs_src::write_sidecar_within(&root,&sidecar,&src,&segments).unwrap();
        let dst = root.join("full.img");
        let cancel = AtomicBool::new(false);
        let size = materialize(&root,&sidecar,&dst,&cancel,&|_,_|{}).unwrap();
        let bytes = fs::read(&dst).unwrap();
        assert_eq!(size,bytes.len() as u64);
        assert_eq!(&bytes[..8],b"DMROMFS1");
        assert_eq!(&bytes[32..end as usize],b"NX-test-file");
        assert_eq!(&bytes[end as usize..],&index);
        assert!(romfs::read_index(&dst).is_ok());
        fs::remove_file(&dst).unwrap();
        fs::OpenOptions::new().write(true).open(&src).unwrap().write_all_at(b"!",segments[0].src_off).unwrap();
        assert!(materialize(&root,&sidecar,&dst,&cancel,&|_,_|{}).is_err());
        assert!(!dst.exists());
        fs::remove_dir_all(&root).unwrap();
    }
}
