//! `u32 length | u8 type | body` framing, used on both the client socket and the holder socket.

use std::io;

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub const MAX_FRAME: usize = 16 << 20;
/// Maximum decompressed VT payload allowed in a `T_SNAPSHOT_ZSTD` frame (zip-bomb cap).
pub const MAX_SNAPSHOT_DECOMPRESSED: usize = MAX_FRAME;
/// Maximum zstd window log accepted on decode (`2^24 = 16 MiB == MAX_FRAME`).
const SNAPSHOT_ZSTD_WINDOW_LOG_MAX: u32 = 24;
/// Compression level for `T_SNAPSHOT_ZSTD` frames (fast, strong ratio on VT streams).
const SNAPSHOT_ZSTD_LEVEL: i32 = 3;

pub const T_JSON: u8 = 1;
pub const T_OUTPUT: u8 = 2;
pub const T_INPUT: u8 = 3;
pub const T_SNAPSHOT: u8 = 4;
pub const T_FILE_DATA: u8 = 5;
pub const T_SNAPSHOT_ZSTD: u8 = 6;

/// FILE_DATA flag: last frame of the stream.
pub const FILE_FIN: u8 = 1;

#[derive(Debug, Clone, PartialEq)]
pub enum Frame {
    Json(serde_json::Value),
    /// PTY output: `data` covers `[seq, seq + data.len())` of the pane's output.
    Output { pane: u64, seq: u64, data: Vec<u8> },
    /// Bytes to write to the PTY.
    Input { pane: u64, data: Vec<u8> },
    /// Terminal state after `seq` bytes, as a VT stream for a `cols`x`rows` terminal.
    Snapshot { pane: u64, seq: u64, cols: u16, rows: u16, data: Vec<u8> },
    /// Bytes of an fs.* transfer stream at `offset` of the file (docs/protocol.md, Files).
    FileData { stream: u64, offset: u64, flags: u8, data: Vec<u8> },
    /// A frame type this build does not know; receivers ignore it.
    Unknown(u8),
}

impl Frame {
    pub fn json(v: serde_json::Value) -> Frame {
        Frame::Json(v)
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut out = vec![0u8; 4];
        match self {
            Frame::Json(v) => {
                out.push(T_JSON);
                serde_json::to_writer(&mut out, v).expect("serializing a Value cannot fail");
            }
            Frame::Output { pane, seq, data } => {
                out.push(T_OUTPUT);
                out.extend_from_slice(&pane.to_be_bytes());
                out.extend_from_slice(&seq.to_be_bytes());
                out.extend_from_slice(data);
            }
            Frame::Input { pane, data } => {
                out.push(T_INPUT);
                out.extend_from_slice(&pane.to_be_bytes());
                out.extend_from_slice(data);
            }
            Frame::Snapshot { pane, seq, cols, rows, data } => {
                out.push(T_SNAPSHOT);
                out.extend_from_slice(&pane.to_be_bytes());
                out.extend_from_slice(&seq.to_be_bytes());
                out.extend_from_slice(&cols.to_be_bytes());
                out.extend_from_slice(&rows.to_be_bytes());
                out.extend_from_slice(data);
            }
            Frame::FileData { stream, offset, flags, data } => {
                out.push(T_FILE_DATA);
                out.extend_from_slice(&stream.to_be_bytes());
                out.extend_from_slice(&offset.to_be_bytes());
                out.push(*flags);
                out.extend_from_slice(data);
            }
            Frame::Unknown(t) => out.push(*t),
        }
        let len = (out.len() - 4) as u32;
        out[..4].copy_from_slice(&len.to_be_bytes());
        out
    }

    pub fn decode(kind: u8, body: Vec<u8>) -> io::Result<Frame> {
        let short = || io::Error::new(io::ErrorKind::InvalidData, "frame body too short");
        let u64_at = |b: &[u8], i: usize| -> io::Result<u64> {
            b.get(i..i + 8).map(|s| u64::from_be_bytes(s.try_into().unwrap())).ok_or_else(short)
        };
        let u16_at = |b: &[u8], i: usize| -> io::Result<u16> {
            b.get(i..i + 2).map(|s| u16::from_be_bytes(s.try_into().unwrap())).ok_or_else(short)
        };
        Ok(match kind {
            T_JSON => Frame::Json(
                serde_json::from_slice(&body).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?,
            ),
            T_OUTPUT => {
                let (pane, seq) = (u64_at(&body, 0)?, u64_at(&body, 8)?);
                Frame::Output { pane, seq, data: body[16..].to_vec() }
            }
            T_INPUT => {
                let pane = u64_at(&body, 0)?;
                Frame::Input { pane, data: body[8..].to_vec() }
            }
            T_SNAPSHOT => {
                let (pane, seq) = (u64_at(&body, 0)?, u64_at(&body, 8)?);
                let (cols, rows) = (u16_at(&body, 16)?, u16_at(&body, 18)?);
                Frame::Snapshot { pane, seq, cols, rows, data: body[20..].to_vec() }
            }
            T_SNAPSHOT_ZSTD => {
                let (pane, seq) = (u64_at(&body, 0)?, u64_at(&body, 8)?);
                let (cols, rows) = (u16_at(&body, 16)?, u16_at(&body, 18)?);
                let data = decompress_snapshot(&body[20..], MAX_SNAPSHOT_DECOMPRESSED)?;
                Frame::Snapshot { pane, seq, cols, rows, data }
            }
            T_FILE_DATA => {
                let (stream, offset) = (u64_at(&body, 0)?, u64_at(&body, 8)?);
                let flags = *body.get(16).ok_or_else(short)?;
                Frame::FileData { stream, offset, flags, data: body[17..].to_vec() }
            }
            other => Frame::Unknown(other),
        })
    }
}

/// Read one frame. `Ok(None)` on a clean EOF at a frame boundary.
pub async fn read_frame<R: AsyncRead + Unpin>(r: &mut R) -> io::Result<Option<Frame>> {
    let mut len = [0u8; 4];
    match r.read_exact(&mut len).await {
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }
    let len = u32::from_be_bytes(len) as usize;
    if len == 0 || len > MAX_FRAME {
        return Err(io::Error::new(io::ErrorKind::InvalidData, format!("bad frame length {len}")));
    }
    let mut buf = vec![0u8; len];
    r.read_exact(&mut buf).await?;
    let kind = buf[0];
    buf.remove(0);
    Frame::decode(kind, buf).map(Some)
}

/// Blocking [`read_frame`], for code that runs before any async runtime (state handover).
pub fn read_frame_sync<R: std::io::Read>(r: &mut R) -> io::Result<Option<Frame>> {
    let mut len = [0u8; 4];
    match r.read_exact(&mut len) {
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }
    let len = u32::from_be_bytes(len) as usize;
    if len == 0 || len > MAX_FRAME {
        return Err(io::Error::new(io::ErrorKind::InvalidData, format!("bad frame length {len}")));
    }
    let mut buf = vec![0u8; len];
    r.read_exact(&mut buf)?;
    let kind = buf[0];
    buf.remove(0);
    Frame::decode(kind, buf).map(Some)
}

pub async fn write_frame<W: AsyncWrite + Unpin>(w: &mut W, frame: &Frame) -> io::Result<()> {
    w.write_all(&frame.encode()).await
}

/// Compress a VT snapshot payload with standard zstd framing.
pub fn compress_snapshot(data: &[u8]) -> io::Result<Vec<u8>> {
    zstd::stream::encode_all(data, SNAPSHOT_ZSTD_LEVEL)
}

/// Encode a `T_SNAPSHOT_ZSTD` frame directly from pre-compressed zstd bytes.
pub fn encode_snapshot_zstd_raw(pane: u64, seq: u64, cols: u16, rows: u16, compressed: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(4 + 1 + 20 + compressed.len());
    let len = (1 + 20 + compressed.len()) as u32;
    out.extend_from_slice(&len.to_be_bytes());
    out.push(T_SNAPSHOT_ZSTD);
    out.extend_from_slice(&pane.to_be_bytes());
    out.extend_from_slice(&seq.to_be_bytes());
    out.extend_from_slice(&cols.to_be_bytes());
    out.extend_from_slice(&rows.to_be_bytes());
    out.extend_from_slice(compressed);
    out
}

/// Compress and encode a `T_SNAPSHOT_ZSTD` frame. Refuses inputs over `MAX_SNAPSHOT_DECOMPRESSED`
/// or compressed wire frames over `MAX_FRAME`.
pub fn encode_snapshot_zstd(pane: u64, seq: u64, cols: u16, rows: u16, data: &[u8]) -> io::Result<Vec<u8>> {
    if data.len() > MAX_SNAPSHOT_DECOMPRESSED {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("snapshot exceeds {MAX_SNAPSHOT_DECOMPRESSED} bytes"),
        ));
    }
    let compressed = compress_snapshot(data)?;
    if 1 + 20 + compressed.len() > MAX_FRAME {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("compressed snapshot frame exceeds {MAX_FRAME} bytes"),
        ));
    }
    Ok(encode_snapshot_zstd_raw(pane, seq, cols, rows, &compressed))
}

/// Decompress a `T_SNAPSHOT_ZSTD` payload with bounded streaming decode, rejecting any stream
/// that expands past `max_bytes` (zip-bomb defense) or asks for a window larger than 16 MiB.
pub fn decompress_snapshot(compressed: &[u8], max_bytes: usize) -> io::Result<Vec<u8>> {
    use std::io::Read;
    if compressed.is_empty() {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "empty zstd snapshot"));
    }
    let mut dec = zstd::stream::read::Decoder::new(compressed)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, format!("bad zstd snapshot: {e}")))?;
    dec.window_log_max(SNAPSHOT_ZSTD_WINDOW_LOG_MAX)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, format!("zstd decoder init: {e}")))?;
    let mut out = Vec::new();
    let mut chunk = [0u8; 64 * 1024];
    loop {
        let n = dec
            .read(&mut chunk)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, format!("zstd decode failed: {e}")))?;
        if n == 0 {
            break;
        }
        let need = out.len().saturating_add(n);
        if need > max_bytes {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("zstd snapshot decompressed size exceeds {max_bytes} bytes"),
            ));
        }
        if need > out.capacity() {
            let want = (out.capacity().max(4096) * 2).clamp(need, max_bytes);
            out.reserve_exact(want - out.len());
        }
        out.extend_from_slice(&chunk[..n]);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn roundtrip_all_types() {
        let frames = vec![
            Frame::Json(serde_json::json!({"id": 1, "method": "hello"})),
            Frame::Output { pane: 7, seq: 1 << 40, data: b"hi\x1b[0m".to_vec() },
            Frame::Input { pane: 3, data: vec![0, 1, 2] },
            Frame::Snapshot { pane: 9, seq: 5, cols: 80, rows: 24, data: b"\x1bc".to_vec() },
            Frame::Output { pane: 1, seq: 0, data: vec![] },
            Frame::FileData { stream: 3, offset: 1 << 33, flags: FILE_FIN, data: b"tail".to_vec() },
        ];
        let mut buf = Vec::new();
        for f in &frames {
            buf.extend(f.encode());
        }
        buf.extend(Frame::Unknown(99).encode());
        let mut r = &buf[..];
        for f in &frames {
            assert_eq!(read_frame(&mut r).await.unwrap().as_ref(), Some(f));
        }
        assert_eq!(read_frame(&mut r).await.unwrap(), Some(Frame::Unknown(99)));
        assert_eq!(read_frame(&mut r).await.unwrap(), None);
    }

    #[tokio::test]
    async fn snapshot_zstd_roundtrips_and_shrinks_vt_payload() {
        let payload = "\x1bc\x1b[H\x1b[2Jhello world from clothod terminal snapshot line\r\n".repeat(400).into_bytes();
        let encoded = encode_snapshot_zstd(42, 999_001, 120, 40, &payload).unwrap();
        assert_eq!(encoded[4], T_SNAPSHOT_ZSTD);
        assert!(encoded.len() < payload.len() / 5, "expected strong compression: {} vs {}", encoded.len(), payload.len());
        let mut r = &encoded[..];
        let decoded = read_frame(&mut r).await.unwrap().unwrap();
        assert_eq!(decoded, Frame::Snapshot { pane: 42, seq: 999_001, cols: 120, rows: 40, data: payload });
    }

    #[tokio::test]
    async fn snapshot_zstd_rejects_zip_bomb_past_max_frame() {
        // 17 MiB of zeroes compresses to ~1 KiB on the wire, but expands past MAX_FRAME (16 MiB).
        let bomb_raw = vec![0u8; MAX_FRAME + 1024];
        let bomb_compressed = compress_snapshot(&bomb_raw).unwrap();
        assert!(bomb_compressed.len() < 8192, "bomb should be tiny on wire: {}", bomb_compressed.len());
        let frame_bytes = encode_snapshot_zstd_raw(7, 1, 80, 24, &bomb_compressed);
        let mut r = &frame_bytes[..];
        let err = read_frame(&mut r).await.unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
        assert!(err.to_string().contains("exceeds"), "unexpected error: {err}");
    }

    #[test]
    fn snapshot_zstd_rejects_oversized_window_corrupt_truncated_and_empty() {
        // Empty payload.
        assert_eq!(decompress_snapshot(&[], MAX_FRAME).unwrap_err().kind(), io::ErrorKind::InvalidData);
        // Corrupt bytes.
        assert_eq!(decompress_snapshot(b"not a zstd frame", MAX_FRAME).unwrap_err().kind(), io::ErrorKind::InvalidData);
        // Valid frame followed by trailing garbage.
        let mut with_garbage = compress_snapshot(b"hello").unwrap();
        with_garbage.extend_from_slice(b"junk");
        assert_eq!(decompress_snapshot(&with_garbage, MAX_FRAME).unwrap_err().kind(), io::ErrorKind::InvalidData);
        // Truncated valid frame.
        let valid = compress_snapshot(&vec![b'a'; 4096]).unwrap();
        assert_eq!(decompress_snapshot(&valid[..valid.len() - 2], MAX_FRAME).unwrap_err().kind(), io::ErrorKind::InvalidData);
        // Exact boundary passes, boundary + 1 fails.
        let exact = compress_snapshot(&vec![b'x'; 2048]).unwrap();
        assert_eq!(decompress_snapshot(&exact, 2048).unwrap().len(), 2048);
        assert_eq!(decompress_snapshot(&exact, 2047).unwrap_err().kind(), io::ErrorKind::InvalidData);
        // Giant window log (> 24, e.g. 27 = 128 MiB) rejected before expanding.
        let mut enc = zstd::stream::write::Encoder::new(Vec::new(), 1).unwrap();
        enc.window_log(27).unwrap();
        std::io::Write::write_all(&mut enc, b"tiny payload with huge window").unwrap();
        let huge_window = enc.finish().unwrap();
        assert_eq!(decompress_snapshot(&huge_window, MAX_FRAME).unwrap_err().kind(), io::ErrorKind::InvalidData);
    }
}
