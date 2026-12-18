// Only called on private, thin arm64 copies in the export scratch directory.
use std::{fs::OpenOptions, io::{self,Read,Write,Seek,SeekFrom},path::Path};
fn invalid() -> io::Error { io::Error::new(io::ErrorKind::InvalidData,"invalid Mach-O signature layout") }
fn word(b:&[u8], i:usize)->usize {
    u32::from_le_bytes(b[i..i+4].try_into().unwrap()) as usize
}
pub fn prepare(path:&Path)->io::Result<()> {
    let mut file=OpenOptions::new().read(true).write(true).open(path)?;
    let mut h=[0u8;32];
    file.read_exact(&mut h)?;
    let count=word(&h,16);
    let len=word(&h,20);
    if word(&h,0)!=0xfeedfacf || len>16*1024*1024 || count>len/8 {return Err(invalid())}
    let mut cmds=vec![0;len];
    file.read_exact(&mut cmds)?;
    let mut pos=0;
    let mut sig=None;
    let mut link=None;
    for _ in 0..count {
        if pos+8>len {return Err(invalid())}
        let size=word(&cmds,pos+4);
        if size<8 || pos+size>len {return Err(invalid())}
        match word(&cmds,pos) {
            0x1d => {
                if size!=16 || sig.is_some() {return Err(invalid())}
                sig=Some((pos,word(&cmds,pos+8),word(&cmds,pos+12)));
            }
            0x19 if size>=72 && &cmds[pos+8..pos+19]==b"__LINKEDIT\0" => link=Some(pos),
            _=>()
        }
        pos+=size;
    }
    if pos!=len {return Err(invalid())}
    let Some((at,off,n))=sig else {return Ok(())};
    let end=file.metadata()?.len();
    if off<32+len || n==0 || (off+n) as u64!=end {return Err(invalid())}
    let l=link.ok_or_else(invalid)?;
    let start=u64::from_le_bytes(cmds[l+40..l+48].try_into().unwrap());
    let size=(off as u64).checked_sub(start).ok_or_else(invalid)?;
    cmds[l+48..l+56].copy_from_slice(&size.to_le_bytes());
    cmds.copy_within(at+16..,at);
    cmds[len-16..].fill(0);
    h[16..20].copy_from_slice(&((count-1) as u32).to_le_bytes());
    h[20..24].copy_from_slice(&((len-16) as u32).to_le_bytes());
    file.seek(SeekFrom::Start(0))?;
    file.write_all(&h)?;
    file.write_all(&cmds)?;
    file.set_len(off as u64)
}
