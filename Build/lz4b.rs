// NUP v1 codec 2, https://github.com/Olmectron/nx2-flow/blob/main/docs/nup-lz4b.md
// Extent positions are relative to the header. Only hold the index and one block pair.
use std::io::{self, Read};

pub(crate) fn decode(
    input: &mut dyn Read,
    logical: u64,
    stored: u64,
    emit: &mut dyn FnMut(&[u8]) -> io::Result<()>,
) -> Result<(), String> {
    let mut header = [0u8; 16];
    let read_error = |err: io::Error| format!("LZ4B: {err}");
    input.read_exact(&mut header).map_err(read_error)?;
    let word = |i: usize| u32::from_le_bytes(header[i..i+4].try_into().unwrap());
    let shift = word(4);
    if &header[..4] != b"LZ4B" || !(12..=16).contains(&shift) || word(12) != 0 {
        return Err("LZ4B: invalid header, block size or flags".into());
    }
    let block = 1u64 << shift;
    let count = u64::from(word(8));
    let first = 16 + (count + 1) * 8;
    if logical == 0 || count != logical.div_ceil(block) || first >= stored || count > 2_097_152 {
        return Err("LZ4B: invalid or excessive block count".into());
    }
    let mut index = vec![0u8; (first - 16) as usize];
    input.read_exact(&mut index).map_err(read_error)?;
    let offset = |i:usize| u64::from_le_bytes(index[i*8..i*8+8].try_into().unwrap());
    if offset(0) != first || offset(count as usize) != stored {
        return Err("LZ4B: inconsistent extent boundaries".into());
    }
    let mut packed = vec![0; block as usize];
    let mut plain = vec![0; block as usize];
    for i in 0..count as usize {
        let size = block.min(logical - i as u64 * block);
        let (a,b) = (offset(i),offset(i+1));
        if b <= a || b > stored || b - a > size {
            return Err(format!("LZ4B: invalid offsets at block {i}"));
        }
        let buf = &mut packed[..(b-a) as usize];
        input.read_exact(buf).map_err(read_error)?;
        if b-a == size {
            emit(buf).map_err(read_error)?;
        } else {
            let dst = &mut plain[..size as usize];
            let n = lz4_flex::block::decompress_into(buf, dst)
                .map_err(|err| format!("LZ4B: block {i}: {err}"))?;
            if n != dst.len() {
                return Err(format!("LZ4B: wrong output size at block {i}"));
            }
            emit(dst).map_err(read_error)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture(shift:u32) -> (Vec<u8>,Vec<u8>) {
        let mut raw = vec![42u8; 1 << shift];
        let data = lz4_flex::block::compress(&raw);
        let mut bytes = b"LZ4B".to_vec();
        for n in [shift,2,0] { bytes.extend(n.to_le_bytes()); }
        let split = 40 + data.len() as u64;
        for n in [40,split,split+3] { bytes.extend(n.to_le_bytes()); }
        bytes.extend(data);
        bytes.extend(b"end");
        raw.extend(b"end");
        (bytes,raw)
    }
    fn unpack(b:&[u8],size:usize) -> Result<Vec<u8>,String> {
        let mut out = Vec::new();
        decode(&mut &b[..],size as u64,b.len() as u64,&mut |c| {out.extend_from_slice(c);Ok(())})?;
        Ok(out)
    }
    #[test]
    fn mixed_and_short_tail() {
        for shift in 12..=16 {
            let (b,raw) = fixture(shift);
            assert_eq!(unpack(&b,raw.len()).unwrap(),raw);
        }
    }
    #[test]
    fn damaged() {
        let (b,raw) = fixture(16);
        for pos in [0,4,8,12,16,31,32] {
            let mut bad = b.clone();
            bad[pos] ^= 128;
            assert!(unpack(&bad,raw.len()).is_err());
        }
        for n in 0..b.len() { assert!(unpack(&b[..n],raw.len()).is_err()); }
        assert!(unpack(&b,raw.len()-1).is_err());
    }
    #[test]
    fn stop_at_prefix() {
        let (b,raw) = fixture(12);
        let mut input = b.as_slice();
        let r = decode(&mut input,raw.len() as u64,b.len() as u64,&mut |_| Err(io::Error::other("stop")));
        assert!(r.is_err());
        assert_eq!(input,b"end");
    }
}
