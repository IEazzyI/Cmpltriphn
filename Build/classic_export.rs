// A distinct unsigned player for the classic renderer. Only reached by an
// explicit export to a Classic subdirectory, never via global process state.
use super::*;
use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom};
const TITLE: &str = "0100535012974000";
const MODULES: [(&str,&str);2] = [
    ("main","d41357a3da356b09fa400b90f303b564"),
    ("sdk","230994acc1eb0f13878dd155361beff3"),
];
const PAGE:u64 = 16384;
const MAX:u64 = 384 << 20;
fn err(msg:&str)->Error { Error::Unsupported(format!("Classic: {msg}")) }
fn check(ok:bool, why:&str) -> Result<()> {
    if ok {Ok(())} else {Err(err(why))}
}
pub(super) fn target(out:&Path)->Option<&'static str> {
    match out.file_name()?.to_str()? {
        "Classic-16.1" => Some("16.1"),
        "Classic-17.0" => Some("17.0"),
        _ => None,
    }
}
fn text(path:&Path, limit:u64)->Result<String> {
    let mut data=String::new();
    File::open(path)?.take(limit+1).read_to_string(&mut data)?;
    check(data.len() as u64 <= limit,"слишком большая таблица")?;
    Ok(data)
}
fn regular(p:&Path)->Result<u64> {
    let m=fs::symlink_metadata(p)?;
    check(m.file_type().is_file(), "неверный тип файла")?;
    Ok(m.len())
}
fn align(n:u64)->u64 { (n+PAGE-1)&!(PAGE-1) }
#[derive(Debug)]
struct Layout {
    text:u64, data_end:u64, front:u64, patch:u64, back:u64, image:u64, size:u64
}
impl Layout {
    fn read(tsv:&str, size:u64, build:&str)->Result<Self> {
        let mut map=HashMap::new();
        for line in tsv.lines() {
            let (k,v)=line.strip_prefix("# ").and_then(|x|x.split_once('\t'))
                .ok_or_else(||err("повреждена таблица модулей"))?;
            if k!="ALIAS_CUT" {
                check(map.insert(k,v.trim()).is_none(),"повтор поля модуля")?;
            }
        }
        check(map.get("BUILD_ID").is_some_and(|s| s.eq_ignore_ascii_case(build)),
              "нужна версия 1.0.38233 (v589824), идентификатор модуля отличается")?;
        check(!matches!(map.get("ARCH"),Some(&"32")|Some(&"0x32")), "требуется ARM64")?;
        for (i,k) in ["KEY_K18_IDX","KEY_KTLS_IDX","KEY_KTLR_IDX","KEY_KGATE_IDX"].iter().enumerate() {
            check(map.get(*k).and_then(|n|n.parse::<usize>().ok())==Some(i),"несовместимая таблица слотов")?;
        }
        let number=|k:&str|->Result<u64>{
            let raw=map.get(k).ok_or_else(||err(k))?;
            let n=raw.trim_start_matches('-');
            check(!raw.starts_with('-') || k=="PATCH_OFF","отрицательный размер")?;
            u64::from_str_radix(n.strip_prefix("0x").unwrap_or(n),16)
                .ok().filter(|v|*v<=MAX).ok_or_else(||err(k))
        };
        let offset=number("PATCH_OFF")?;
        let key=number("KEY_PAGE_OFF")?;
        let tx=align(number("TEXT_END")?);
        check(size<=MAX && tx>0 && size>=tx && offset>0 && offset%PAGE==0 &&
            key>=tx && key%PAGE==0 && number("KEY_PAGE_SIZE")?==PAGE,"неверные границы ARM64")?;
        if map["PATCH_OFF"].starts_with('-') {
            let file=number("FILE_IMAGE_LEN")?;
            let image=number("IMAGE_SIZE")?;
            let back=if map.contains_key("BACK_LEN"){number("BACK_LEN")?}else{0};
            check(file>=tx && file<=key && file%PAGE==0 && image%PAGE==0 &&
                key+PAGE+back<=image && back%PAGE==0 && size>file+back &&
                (back==0 || (size%PAGE==0 && number("BACK_OFF")?+back==image)),
                "неверная разметка FAR")?;
            let patch=align(size)-file-back;
            check(patch<=offset && image+offset<=MAX,"не хватает места для секции FAR")?;
            Ok(Self{text:tx,data_end:file,front:offset,patch,back,image:image+offset,size})
        } else {
            check(key+PAGE<=offset && offset<=size, "неверное смещение данных")?;
            Ok(Self{text:tx,data_end:offset,front:0,patch:align(size)-offset,back:0,image:align(size),size})
        }
    }
}

fn word(data:&[u8], pos:usize)->u32 {u32::from_le_bytes(data[pos..pos+4].try_into().unwrap())}
fn quad(data:&[u8], pos:usize)->u64 {u64::from_le_bytes(data[pos..pos+8].try_into().unwrap())}
fn name(data:&[u8])->Result<&str> {
    Ok(std::str::from_utf8(data).map_err(|_|err("имя секции"))?.trim_end_matches('\0'))
}
struct Slot { head:usize, offset:u64, capacity:u64 }
struct Template { header:Vec<u8>, slots:HashMap<String,Slot> }
impl Template {
    fn parse(f:&mut File)->Result<Self> {
        let length=f.metadata()?.len();
        let mut header=vec![0;32];
        f.rewind()?;
        f.read_exact(&mut header)?;
        let count=word(&header,16);
        let size=word(&header,20) as usize;
        check(word(&header,0)==0xfeedfacf && word(&header,4)==0x100000c && word(&header,12)==2
            && size<=1<<20 && count<=4096 && length<=MAX,"ожидался ARM64-плеер")?;
        header.resize(32+size,0);
        f.read_exact(&mut header[32..])?;
        let mut pos=32;
        let mut ios=false;
        let mut slots=HashMap::new();
        for _ in 0..count {
            check(pos+8<=header.len(),"обрезана команда")?;
            let n=word(&header,pos+4) as usize;
            check(n>=8 && pos+n<=header.len(),"размер команды")?;
            match word(&header,pos) {
                0x1d=>return Err(err("шаблон уже подписан")),
                0x32 if n>=24 => ios=word(&header,pos+8)==2 && word(&header,pos+12)==0x100100,
                0x19 if n>=72 => {
                    let seg=name(&header[pos+8..pos+24])?;
                    if seg=="__TEXT" {check(word(&header,pos+56)==7 && word(&header,pos+60)==5,"режим __TEXT")?;}
                    let cnt=word(&header,pos+64) as usize;
                    check(72+80*cnt<=n,"таблица секций")?;
                    for i in 0..cnt {
                        let h=pos+72+i*80;
                        let sec=name(&header[h..h+16])?;
                        if !sec.starts_with("__dm") && sec!="__img" {continue}
                        let off=word(&header,h+48) as u64;
                        let cap=quad(&header,h+40);
                        check(cap<=length && off>=header.len() as u64 && off+cap<=length &&
                             (cap==8 || (off|cap|quad(&header,h+32))%PAGE==0), "границы секции плеера")?;
                        check(slots.insert(format!("{seg}/{sec}"),Slot{head:h,offset:off,capacity:cap}).is_none(),"повтор секции")?;
                    }
                }
                _=>{}
            }
            pos+=n;
        }
        check(ios && pos==header.len(), "ожидался плеер iOS 16.1")?;
        let mut ranges:Vec<_>=slots.values().map(|s|(s.offset,s.offset+s.capacity)).collect();
        ranges.sort_unstable();
        check(ranges.windows(2).all(|pair|pair[0].1<=pair[1].0),"пересечение секций")?;
        Ok(Self{header,slots})
    }
    fn reserve(&mut self,key:String,len:u64,rename:Option<String>)->Result<u64>{
        let s=self.slots.remove(&key).ok_or_else(||err(&key))?;
        check(len<=s.capacity,"модуль больше зарезервированного места")?;
        self.header[s.head+40..s.head+48].copy_from_slice(&len.to_le_bytes());
        if let Some(n)=rename {
            check(n.len()<16,"слишком длинное имя секции")?;
            self.header[s.head..s.head+16].fill(0);
            self.header[s.head..s.head+n.len()].copy_from_slice(n.as_bytes());
        }
        Ok(s.offset)
    }
    fn embed(&mut self, file:&mut File, module:&mut File, m:&str, l:&Layout, cancelled:&dyn Fn()->bool)->Result<()> {
        let x=self.reserve(format!("__TEXT/__dm{m}img"), l.image,
            (l.front>0).then(||format!("__dm{m}far")))?;
        let w=self.reserve(format!("__DM{m}W/__img"),l.data_end-l.text,None)?;
        let plen=self.reserve(format!("__DATA_CONST/__dm{m}plen"),8,None)?;
        if l.front>0 {
            file.seek(SeekFrom::Start(plen))?;
            file.write_all(&l.patch.to_le_bytes())?;
        }
        let mut buffer=vec![0;1<<20];
        let mut copy=|src:u64,dst:u64,len:u64|->Result<()>{
            module.seek(SeekFrom::Start(src))?;
            file.seek(SeekFrom::Start(dst))?;
            let mut left=len;
            while left>0 {
                if cancelled(){return Err(Error::Cancelled)}
                let n=left.min(buffer.len() as u64) as usize;
                module.read_exact(&mut buffer[..n])?;
                file.write_all(&buffer[..n])?;
                left-=n as u64;
            }
            Ok(())
        };
        copy(0,x+l.front,l.text)?;
        copy(l.text,w,l.data_end-l.text)?;
        copy(l.data_end,if l.front>0{x}else{x+l.data_end},l.size-l.data_end-l.back)?;
        if l.back>0 {copy(l.size-l.back,x+l.image-l.back,l.back)?;}
        Ok(())
    }
}

fn root(req:&Request<'_>)->PathBuf { req.app_bundle.join("Classic").join(TITLE) }
fn module(req:&Request<'_>,m:&str,id:&str)->Result<(Layout,PathBuf)> {
    let flat=req.documents.join("extract/flat");
    let bin=flat.join(format!("{m}.patched.bin"));
    let header=flat.join(format!("{m}.fixups.tsv"));
    for ext in ["fixups.tsv","gates.tsv","cuts.tsv","obs.tsv"] {
        regular(&flat.join(format!("{m}.{ext}")))?;
    }
    let l=Layout::read(&text(&header,4<<20)?,regular(&bin)?,id)?;
    Ok((l,bin))
}
fn check_vk(pack:&Path)->Result<()> {
    let table=text(&pack.join("vk/vk_shaders.tsv"),16<<20)?;
    let mut stages=BTreeSet::new();
    let mut seen=BTreeSet::new();
    for row in table.lines().filter(|l| !l.is_empty() && !l.starts_with('#')) {
        let mut fields=row.split('\t');
        let k=fields.next().unwrap_or("");
        let stage=fields.next().unwrap_or("");
        let bindings=fields.next().ok_or_else(||err("строка таблицы Vulkan"))?;
        check(k.len()==16 && k.bytes().all(|b|b.is_ascii_hexdigit()) && seen.insert(k),"ключ шейдера Vulkan")?;
        check(row.len()<4095 && matches!(stage,"vert"|"frag"),"стадия Vulkan не поддерживается этим профилем")?;
        stages.insert(stage);
        check(bindings.split_whitespace().count()<=24,"слишком много привязок Vulkan")?;
        for binding in bindings.split_whitespace() {
            let (kind,rest)=binding.split_once(':').ok_or_else(||err("ресурс Vulkan"))?;
            let (set,rest)=rest.split_once('.').ok_or_else(||err("индекс Vulkan"))?;
            let (index,slot)=rest.split_once('=').ok_or_else(||err("слот Vulkan"))?;
            let (slot,n)=slot.split_once('*').unwrap_or((slot,"1"));
            let num=|v:&str|v.parse::<u16>().map_err(|_|err("несовместимая таблица Vulkan"));
            let limit=match kind {"s"|"c"=>16,"t"|"u"|"b"|"p"=>31,_=>return Err(err("профиль не поддерживает этот ресурс Vulkan"))};
            num(index)?;
            check(num(set)?<8 && num(n)?>0 && num(slot)?.checked_add(num(n)?).is_some_and(|v|v<=limit),
                "слишком много ресурсов для Classic")?;
        }
        let src=pack.join(format!("vk/msl/{k}.metal"));
        check(regular(&src)?>0,"нет исходника шейдера Vulkan")?;
    }
    check(stages.contains("vert") && stages.contains("frag"),"нет пары вершинных и пиксельных шейдеров")
}

pub(super) fn prepare(req:&Request<'_>,p:&mut Plan)->Result<()> {
    let Some(version)=target(req.out_dir) else {return Ok(())};
    check(req.title_id.eq_ignore_ascii_case(TITLE) && current_title_id(req.documents).as_deref()==Some(TITLE),
          "этот локальный профиль предназначен только для Hades")?;
    check(req.include_romfs && req.include_shaders,"нужен экспорт с данными и шейдерами")?;
    let folder=root(req);
    let size=text(&folder.join("size.txt"),32)?.trim().parse::<u64>().map_err(|_|err("размер плеера"))?;
    check(size>0 && size<=MAX && regular(&folder.join("player.z"))?>0,"нет шаблона Classic")?;
    let flat=req.documents.join("extract/flat");
    if flat.join("nro.tsv").exists() {
        check(!text(&flat.join("nro.tsv"),1<<20)?.lines().any(|l|
            !l.is_empty() && !l.starts_with('#') && !l.starts_with("refused\t")), "дополнительные модули NRO не поддерживаются")?;
    }
    for (m,id) in MODULES { module(req,m,id)?; }
    check_vk(req.shader_pack)?;
    let mut info=read_plist(&folder.join("Player.plist"))?;
    check(info.get("DMTitleID").and_then(Value::as_str)==Some(TITLE) &&
          info.get("CFBundleExecutable").and_then(Value::as_str)==Some("DmIOS") &&
          info.get("MinimumOSVersion").and_then(Value::as_str)==Some("16.1"),"чужой шаблон")?;
    p.bundle_id=format!("com.ieazzyi.nxforge.classic.{TITLE}");
    info.set("MinimumOSVersion",Value::String(version.into()));
    info.set("CFBundleIdentifier",Value::String(p.bundle_id.clone()));
    info.set("CFBundleDisplayName",Value::String(format!("{} Classic",req.game_name)));
    p.info_plist=info.to_xml();
    p.main_exe=format!("{}DmIOS",p.app_prefix);
    // Conservative estimate: budget the inflated player and its output even
    // if the modern executable and its libraries would have been smaller.
    p.sizes.total+=size*2;
    p.warnings=vec![format!("Classic • iOS {version}+ • Vulkan. Запуск на A11 не проверен.")];
    Ok(())
}

fn inflate(folder:&Path,exe:&Path,cancelled:&dyn Fn()->bool)->Result<()> {
    let size=text(&folder.join("size.txt"),32)?.trim().parse::<u64>().map_err(|_|err("размер плеера"))?;
    check(size<=MAX,"плеер слишком большой")?;
    let mut src=flate2::read::ZlibDecoder::new(File::open(folder.join("player.z"))?);
    let mut f=fs::OpenOptions::new().write(true).create_new(true).open(exe)?;
    let mut buf=vec![0;1<<20];
    let mut total=0;
    loop {
        if cancelled(){return Err(Error::Cancelled)}
        let n=src.read(&mut buf)?;
        if n==0 {break}
        total+=n as u64;
        check(total<=size,"размер шаблона отличается")?;
        f.write_all(&buf[..n])?;
    }
    check(total==size,"неполный шаблон")
}

pub(super) fn stage(req:&Request<'_>,p:&mut Plan,scratch:&Path,cancelled:&dyn Fn()->bool)->Result<()> {
    let Some(version)=target(req.out_dir) else {return Ok(())};
    let folder=root(req);
    let exe=scratch.join("DmIOS");
    inflate(&folder,&exe,cancelled)?;
    let mut file=fs::OpenOptions::new().read(true).write(true).open(&exe)?;
    let mut t=Template::parse(&mut file)?;
    for (m,id) in MODULES {
        let (layout,path)=module(req,m,id)?;
        t.embed(&mut file,&mut File::open(path)?,m,&layout,cancelled)?;
    }
    file.rewind()?;
    file.write_all(&t.header)?;
    file.sync_all()?;
    drop(file);

    let prefix=&p.app_prefix;
    let game=format!("{prefix}{FOLDER}/");
    let mut entries=Vec::new();
    let mut image=false;
    let mut font=false;
    for mut e in std::mem::take(&mut p.entries) {
        let Some(rel)=e.name.strip_prefix(prefix) else {continue};
        let path=if let Some(rel)=e.name.strip_prefix(&game) {
            if rel=="extract/RomFS.img" {
                image=true;
                "romfs.img".to_owned()
            } else if rel=="extract/control.nacp" {
                "dm/control.nacp".to_owned()
            } else if let Some(name)=rel.strip_prefix("extract/flat/") {
                if !MODULES.iter().any(|(m,_)| name.strip_prefix(*m).is_some_and(|s|
                    matches!(s,".fixups.tsv"|".gates.tsv"|".cuts.tsv"|".obs.tsv"|".exefs.tsv"))){continue}
                format!("dm/{name}")
            } else if let Some(name)=rel.strip_prefix("pack/vk/") {
                if name!="vk_shaders.tsv" && !(name.starts_with("msl/") && name.ends_with(".metal")) {continue}
                format!("msl/vk/{name}")
            } else if rel.contains("/aoc/") {
                return Err(err("DLC не поддерживается в локальном профиле"));
            } else {continue}
        } else if rel.starts_with("dm/font/") || rel.starts_with("Licenses/") {
            if rel.starts_with("dm/font/") && rel.ends_with(".ttf") {font=true;}
            rel.to_owned()
        } else {continue};
        check(matches!(&e.src,Src::File(_)),"неверный тип ресурса")?;
        if let Src::File(ref src)=e.src {check(regular(src)?==e.size, "размер ресурса изменился")?;}
        e.name=format!("{prefix}{path}");
        entries.push(e);
    }
    check(image && font,"требуется полный RomFS и системные шрифты")?;
    let mut add=|name:&str,src:Src,mode:u32|->Result<()>{
        let size=match &src { Src::File(f)=>regular(f)?,Src::Bytes(b)=>b.len() as u64,_=>return Err(err("источник")) };
        entries.push(Entry{name:format!("{prefix}{name}"),mode,mtime:now_unix(),size,src});
        Ok(())
    };
    add("DmIOS",Src::File(exe),0o100755)?;
    add("Info.plist",Src::Bytes(p.info_plist.clone()),0o100644)?;
    for (from,to) in [("LICENSE.txt","Classic-LICENSE.txt"),("launcher.json","dm/launcher.json"),("env.txt","dm/env.txt")] {
        let f=folder.join(from);
        if from!="env.txt" || f.exists(){add(to,Src::File(f),0o100644)?;}
    }
    let receipt=format!("format\t1\ntitle_id\t{TITLE}\nbundle_id\t{}\nengine\tclassic-vk\nminimum_os\t{version}\nromfs\tfull\nshaders\tpresent\n",p.bundle_id);
    add("ExportedGame/manifest.tsv",Src::Bytes(receipt.into_bytes()),0o100644)?;
    p.sizes.total=entries.iter().map(|e|e.size).sum();
    p.sizes.files=entries.len();
    p.entries=entries;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn layout(offset:&str, more:&str, size:u64)->Result<Layout>{
        Layout::read(&format!("# TEXT_END\t0x3800\n# PATCH_OFF\t{offset}\n# KEY_PAGE_OFF\t0x8000\n# KEY_PAGE_SIZE\t0x4000\n# KEY_K18_IDX\t0\n# KEY_KTLS_IDX\t1\n# KEY_KTLR_IDX\t2\n# KEY_KGATE_IDX\t3\n# BUILD_ID\tAAAA\n{more}"),size,"aaaa")
    }
    #[test]
    fn standalone() {
        assert_eq!(target(Path::new("/Documents/Exports")),None);
        assert_eq!(target(Path::new("/Documents/Exports/Classic-16.1")),Some("16.1"));
        assert_eq!(target(Path::new("/Documents/Exports/Classic-17.0")),Some("17.0"));
        assert_eq!(target(Path::new("/Documents/Exports/Classic-16.0")),None);
    }
    #[test]
    fn legacy_image() {
        let l=layout("0xc000","",0xc012).unwrap();
        assert_eq!((l.text,l.data_end,l.front,l.image),(PAGE,3*PAGE,0,4*PAGE));
        assert!(layout("0x8000","",4*PAGE).is_err());
        assert!(layout("0xc000","",2*PAGE).is_err());
        assert!(layout("0xc000","# ARCH\t32\n",4*PAGE).is_err());
        assert!(layout("0xc000","# BUILD_ID\tbbbb\n",4*PAGE).is_err());
    }
    #[test]
    fn signed_front() {
        let extra="# FILE_IMAGE_LEN\t0x8000\n# IMAGE_SIZE\t0x10000\n# BACK_LEN\t0x4000\n# BACK_OFF\t0xc000\n";
        let l=layout("-0x8000",extra,4*PAGE).unwrap();
        assert_eq!((l.text,l.data_end,l.front,l.patch,l.back,l.image),(PAGE,2*PAGE,2*PAGE,PAGE,PAGE,6*PAGE));
        assert!(layout("-0x4000",extra,5*PAGE).is_err());
        assert!(layout("-0x8000","",4*PAGE).is_err());
    }
}
