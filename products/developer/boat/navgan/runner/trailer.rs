use core::num::ParseIntError;
use core::str;
use std::io;

use bytes::{Bytes, BytesMut};
use memchr::memchr;
use rasm_processes::streams::BytePattern;
use tokio_util::codec::Decoder;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, serde::Serialize)]
pub(crate) struct Resources {
    pub memory_peak_bytes: Option<u64>,
    pub memory_total_bytes: Option<u64>,
    pub oom_kills_since_last_run: Option<u64>,
    pub disk_free_bytes: Option<u64>,
    pub cpu_usage_usec: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Finished {
    pub exit_code: i32,
    pub tree: String,
    pub patch_bytes: u64,
    pub resources: Resources,
    pub cpu_steal_percent: Option<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Trailer {
    Done(Finished),
    NeedFull,
}

impl Trailer {
    fn parse(line: &[u8]) -> Option<Self> {
        let mut fields = line.split(u8::is_ascii_whitespace).filter(|part| !part.is_empty());
        match fields.next()? {
            b"needfull" => Some(Self::NeedFull),
            code if let Ok(exit_code) = u8::from_ascii_bytes(code)
                && let Ok(tree) = str::from_utf8(fields.next()?) =>
            {
                let [patch, steal, peak, total, kills, free, cpu] = [(); 7].map(|()| match fields.next().map(u64::from_ascii_bytes) {
                    Some(Ok(value)) => Some(value),
                    Some(Err(ParseIntError { .. })) | None => None,
                });
                Some(Self::Done(Finished {
                    exit_code: exit_code.into(),
                    tree: tree.to_owned(),
                    patch_bytes: patch.unwrap_or(0),
                    resources: Resources { memory_peak_bytes: peak, memory_total_bytes: total, oom_kills_since_last_run: kills, disk_free_bytes: free, cpu_usage_usec: cpu },
                    cpu_steal_percent: steal.and_then(|percent| u8::try_from(percent).ok()),
                }))
            }
            _ => None,
        }
    }
}

#[derive(Debug)]
pub(crate) enum Piece {
    Stdout(Bytes),
    Stderr(Bytes),
    Event { text: String, bytes: usize },
    Trailer(Option<Trailer>),
    Partial(Bytes),
}

pub(crate) struct TrailerFilter {
    marker: BytePattern,
    complete: bool,
}

impl TrailerFilter {
    pub(crate) fn new(nonce: &str) -> Self { Self { marker: BytePattern::new(format!("\n{nonce}").as_bytes()), complete: false } }
}

impl Decoder for TrailerFilter {
    type Item = Piece;
    type Error = io::Error;

    fn decode(&mut self, src: &mut BytesMut) -> io::Result<Option<Piece>> {
        let boundary = self.marker.matches(src, |next| matches!(next, Some(b'!' | b' '))).next();
        Ok(match boundary {
            _ if self.complete => {
                src.clear();
                None
            }
            Some(span) if span.start == 0 => {
                let body = span.end + 1;
                memchr(b'\n', &src[body..]).map(|len| {
                    let bytes = body + len + 1;
                    let line = src.split_to(bytes);
                    let payload = &line[body..body + len];
                    match line[span.end] {
                        b'!' => Piece::Event { text: String::from_utf8_lossy(payload).trim().to_owned(), bytes },
                        _ => {
                            self.complete = true;
                            Piece::Trailer(Trailer::parse(payload))
                        }
                    }
                })
            }
            found => {
                let end = found.map_or_else(|| self.marker.suffix_start(src), |span| span.start);
                (end > 0).then(|| Piece::Stderr(src.split_to(end).freeze()))
            }
        })
    }

    fn decode_eof(&mut self, buf: &mut BytesMut) -> io::Result<Option<Piece>> {
        let pending = !buf.is_empty() && self.marker.matches(buf, |next| next == Some(b' ')).next().is_none();
        Ok(pending.then(|| Piece::Partial(buf.split().freeze())))
    }
}
