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
