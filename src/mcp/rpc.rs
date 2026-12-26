//! JSON-RPC 2.0 framing helpers (newline-delimited and LSP `Content-Length` framing).

use std::io::{BufRead, Read, Write};

use anyhow::{anyhow, bail, Result};
use serde_json::{json, Value};

/// Upper bound for one JSON-RPC message, so a bogus header or runaway line cannot exhaust memory.
pub(super) const MAX_FRAME_BYTES: u64 = 64 * 1024 * 1024;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Framing {
    Line,
    ContentLength,
}

pub(super) fn ok_rpc(id: Value, result: Value) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": result
    })
}

pub(super) fn err_rpc(id: Value, code: i32, message: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {
            "code": code,
            "message": message
        }
    })
}

/// Reads one message (`Ok(None)` on EOF). Malformed JSON is returned inside the frame so the
/// caller can answer with a JSON-RPC parse error instead of shutting the server down.
pub(super) fn read_rpc_frame<R: BufRead>(
    reader: &mut R,
) -> Result<Option<(Framing, serde_json::Result<Value>)>> {
    loop {
        let Some(line) = read_line_bounded(reader)? else {
            return Ok(None);
        };
        let trimmed = line.trim_ascii();
        if trimmed.is_empty() {
            continue;
        }
        let Some(len) = content_length(trimmed)? else {
            return Ok(Some((Framing::Line, serde_json::from_slice(trimmed))));
        };
        while read_line_bounded(reader)?.is_some_and(|h| !h.trim_ascii().is_empty()) {}
        let mut body = Vec::new();
        reader.take(len).read_to_end(&mut body)?;
        if u64::try_from(body.len()) != Ok(len) {
            bail!("unexpected EOF inside a {len}-byte JSON-RPC message");
        }
        return Ok(Some((Framing::ContentLength, serde_json::from_slice(&body))));
    }
}

fn read_line_bounded<R: BufRead>(reader: &mut R) -> Result<Option<Vec<u8>>> {
    let mut line = Vec::new();
    let n = reader.take(MAX_FRAME_BYTES).read_until(b'\n', &mut line)?;
    if n == 0 {
        return Ok(None);
    }
    if line.last() != Some(&b'\n') && u64::try_from(n) == Ok(MAX_FRAME_BYTES) {
        bail!("JSON-RPC message exceeds {MAX_FRAME_BYTES} bytes");
    }
    Ok(Some(line))
}

/// Parses a `Content-Length: N` header line (case-insensitive); `None` if `line` is not one.
fn content_length(line: &[u8]) -> Result<Option<u64>> {
    let Some((key, value)) = std::str::from_utf8(line).ok().and_then(|s| s.split_once(':')) else {
        return Ok(None);
    };
    if !key.trim().eq_ignore_ascii_case("content-length") {
        return Ok(None);
    }
    let len: u64 = value
        .trim()
        .parse()
        .map_err(|_| anyhow!("invalid Content-Length header"))?;
    if len > MAX_FRAME_BYTES {
        bail!("Content-Length {len} exceeds {MAX_FRAME_BYTES} bytes");
    }
    Ok(Some(len))
}

pub(super) fn write_rpc_frame<W: Write>(writer: &mut W, framing: Framing, msg: &Value) -> Result<()> {
    let bytes = serde_json::to_vec(msg)?;
    match framing {
        Framing::Line => {
            writer.write_all(&bytes)?;
            writer.write_all(b"\n")?;
        }
        Framing::ContentLength => {
            write!(writer, "Content-Length: {}\r\n\r\n", bytes.len())?;
            writer.write_all(&bytes)?;
        }
    }
    writer.flush()?;
    Ok(())
}
