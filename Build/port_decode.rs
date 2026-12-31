// Swift owns the descriptors and closes them after this synchronous call.
use ibuilder_pipeline::nro::{lz4_block, yaz0_decompress};
use lz4_flex::frame::FrameDecoder;
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::BorrowedFd;

fn decode(kind: u32, input: &mut dyn Read, output: &mut dyn Write, limit: u64) -> io::Result<()> {
    let invalid = || io::Error::from(io::ErrorKind::InvalidData);
    match kind {
        1 => {
            // The caller delimits exactly one LZ4 frame using NRA0.compressed_size.
            let mut frame = FrameDecoder::new(input);
            let written = io::copy(&mut frame.by_ref().take(limit + 1), output)?;
            if written != limit || frame.into_inner().read(&mut [0])? != 0 {
                return Err(invalid());
            }
        }
        2 => {
            let mut remaining = limit;
            ibuilder_nup::default_backend().decode_frame(input, &mut |block| {
                remaining = remaining.checked_sub(block.len() as u64).ok_or_else(invalid)?;
                output.write_all(block)
            }).map_err(|_| invalid())?;
        }
        3 | 4 => {
            // The existing raw LZ4 and Yaz0 readers need contiguous compressed data.
            let mut raw = Vec::new();
            input.read_to_end(&mut raw)?;
            let offset = if kind == 3 { 0 } else { 4 };
            let size = raw.get(offset..offset + 4).ok_or_else(invalid)?;
            let expected = u32::from_be_bytes(size.try_into().map_err(|_| invalid())?) as usize;
            if expected < 4096 || expected as u64 > limit {
                return Err(invalid());
            }
            let bytes = if kind == 3 {
                lz4_block(&raw[4..], expected)
            } else {
                yaz0_decompress(&raw)
            }.map_err(|_| invalid())?;
            output.write_all(&bytes)?;
        }
        _ => return Err(invalid()),
    }
    Ok(())
}

/// Both file descriptors must remain open, positioned and exclusively used by
/// this call until it returns. Success is followed by NRO validation in Swift.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn forge_decode_port(
    kind: u32, source: i32, destination: i32, length: u64, limit: u64,
) -> i32 {
    super::guard(-1, || {
        if source < 0 || destination < 0 || source == destination || length == 0
            || length > 512 << 20 || limit > 512 << 20
            || (matches!(kind, 3 | 4) && (length > 128 << 20 || limit > 128 << 20)) {
            return -1;
        }
        let Ok(src) = (unsafe { BorrowedFd::borrow_raw(source) }).try_clone_to_owned() else { return -1 };
        let Ok(dst) = (unsafe { BorrowedFd::borrow_raw(destination) }).try_clone_to_owned() else { return -1 };
        let mut reader = File::from(src).take(length);
        if decode(kind, &mut reader, &mut File::from(dst), limit).is_ok() && reader.limit() == 0 {
            0
        } else {
            -1
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use lz4_flex::frame::FrameEncoder;

    #[test]
    fn decode_nro_wrappers_and_enforce_limits() {
        let mut image = vec![0x41u8; 4096];
        image[16..20].copy_from_slice(b"NRO0");
        image[24..28].copy_from_slice(&4096u32.to_le_bytes());
        let mut frame = FrameEncoder::new(Vec::new());
        frame.write_all(&image).unwrap();
        let mut raw = 4096u32.to_be_bytes().to_vec();
        raw.extend(lz4_flex::block::compress(&image));
        let mut yaz = b"Yaz0".to_vec();
        yaz.extend(4096u32.to_be_bytes());
        yaz.extend([0; 8]);
        for bytes in image.chunks_exact(8) {
            yaz.push(255);
            yaz.extend_from_slice(bytes);
        }
        // A single-segment Zstandard frame with one final uncompressed block.
        let mut zs = vec![0x28, 0xb5, 0x2f, 0xfd, 0x60, 0, 15, 1, 128, 0];
        zs.extend_from_slice(&image);
        for (kind, data) in [(1, frame.finish().unwrap()), (2, zs), (3, raw), (4, yaz)] {
            let mut out = Vec::new();
            decode(kind, &mut data.as_slice(), &mut out, 4096).unwrap();
            assert_eq!(out, image, "codec {kind}");
            assert!(decode(kind, &mut data.as_slice(), &mut io::sink(), 4095).is_err());
            assert!(decode(kind, &mut &data[..8], &mut io::sink(), 4096).is_err());
        }
    }
}
