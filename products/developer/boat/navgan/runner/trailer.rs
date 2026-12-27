use core::ops::Range;
use core::str;
use std::error::Report;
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
        let measure = |value: &[u8]| match value {
            b"-" => None,
            number => u64::from_ascii_bytes(number).inspect_err(|error| tracing::debug!(error = %Report::new(error), "invalid runner trailer measurement")).ok(),
        };
        match fields.next()? {
            b"needfull" => Some(Self::NeedFull),
            code => {
                let exit_code = u8::from_ascii_bytes(code).inspect_err(|error| tracing::debug!(error = %Report::new(error), "invalid runner exit status")).ok()?.into();
                let tree = str::from_utf8(fields.next()?).inspect_err(|error| tracing::debug!(error = %Report::new(error), "invalid runner tree")).ok()?.to_owned();
                let [patch, steal, peak, total, kills, free, cpu] = core::array::from_fn(|_| measure(fields.next()?));
                Some(Self::Done(Finished {
                    exit_code,
                    tree,
                    patch_bytes: patch.unwrap_or(0),
                    resources: Resources { memory_peak_bytes: peak, memory_total_bytes: total, oom_kills_since_last_run: kills, disk_free_bytes: free, cpu_usage_usec: cpu },
                    cpu_steal_percent: steal.and_then(|percent| u8::try_from(percent).ok()),
                }))
            }
        }
    }
}

#[derive(Debug)]
pub(crate) enum Piece {
    Stdout(Bytes),
    Stderr(Bytes),
    Event { payload: Bytes, bytes: usize },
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
        let boundary = (!self.complete).then(|| self.marker.matches(src, |next| matches!(next, Some(b'!' | b' '))).next()).flatten();
        Ok(match (self.complete, boundary) {
            (true, _) => {
                src.clear();
                None
            }
            (false, Some(Range { start: 0, end })) => {
                let body = end + 1;
                memchr(b'\n', &src[body..]).map(|len| {
                    let bytes = body + len + 1;
                    let line = src.split_to(bytes);
                    match line[end] {
                        b'!' => Piece::Event { payload: line.freeze().slice(body..body + len), bytes },
                        _ => {
                            self.complete = true;
                            Piece::Trailer(Trailer::parse(&line[body..body + len]))
                        }
                    }
                })
            }
            (false, found) => {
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
