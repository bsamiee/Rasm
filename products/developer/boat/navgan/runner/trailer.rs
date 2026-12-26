// --- [MODULES] -------------------------------------------------------------------------

use core::{mem, str};

use bytes::{Buf as _, Bytes};
use memchr::memchr;
use rasm_processes::streams::BytePattern;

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

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Piece {
    Bytes(Bytes),
    Event(String),
}

#[derive(Debug)]
pub(crate) struct TrailerFilter {
    marker: BytePattern,
    held: Bytes,
    ended: bool,
    consumed: u64,
}

impl TrailerFilter {
    #[must_use]
    pub(crate) fn new(nonce: &str) -> Self { Self { marker: BytePattern::new(format!("\n{nonce}").as_bytes()), held: Bytes::new(), ended: false, consumed: 0 } }

    pub(crate) fn push(&mut self, chunk: Bytes) {
        self.held = match self.held.len() {
            0 => chunk,
            _ if self.complete() => mem::take(&mut self.held),
            _ => Bytes::from([self.held.as_ref(), chunk.as_ref()].concat()),
        };
    }

    pub(crate) fn end(&mut self) -> Bytes { (!self.ended).then(|| mem::take(&mut self.held)).unwrap_or_default() }

    #[must_use]
    pub(crate) const fn consumed(&self) -> u64 { self.consumed }

    #[must_use]
    pub(crate) fn complete(&self) -> bool { self.trailer().is_some() }

    #[must_use]
    pub(crate) fn result(&self) -> Option<Trailer> {
        let mut fields = str::from_utf8(self.trailer()?).ok()?.split_ascii_whitespace();
        match fields.next()? {
            "needfull" => Some(Trailer::NeedFull),
            code => {
                let exit_code = code.parse::<u8>().ok()?.into();
                let tree = fields.next()?.into();
                let [patch, steal, peak, total, kills, free, cpu] = [(); 7].map(|()| fields.next().and_then(|field| field.parse::<u64>().ok()));
                Some(Trailer::Done(Finished {
                    exit_code,
                    tree,
                    patch_bytes: patch.unwrap_or(0),
                    resources: Resources { memory_peak_bytes: peak, memory_total_bytes: total, oom_kills_since_last_run: kills, disk_free_bytes: free, cpu_usage_usec: cpu },
                    cpu_steal_percent: steal.and_then(|percent| u8::try_from(percent).ok()),
                }))
            }
        }
    }

    fn trailer(&self) -> Option<&[u8]> {
        self.ended.then_some(())?;
        memchr(b'\n', &self.held).map(|line| &self.held[..line])
    }

    pub(crate) fn next(&mut self) -> Option<Piece> {
        (!self.ended).then_some(())?;
        let boundary = self.marker.matches(&self.held, |next| matches!(next, None | Some(b'!' | b' '))).next();
        match boundary {
            Some(span) if span.start == 0 => match self.held.get(span.end) {
                Some(b'!') => {
                    let body = span.end + 1;
                    let line = body + memchr(b'\n', &self.held[body..])?;
                    let event = String::from_utf8_lossy(&self.held[body..line]).trim().to_owned();
                    self.consumed = (event != "attached").then_some(self.consumed + line as u64 + 1).unwrap_or_default();
                    self.held.advance(line + 1);
                    Some(Piece::Event(event))
                }
                Some(_) => {
                    self.held.advance(span.end + 1);
                    self.ended = true;
                    None
                }
                None => None,
            },
            found => {
                let end = found.map_or_else(|| self.marker.suffix_start(&self.held), |span| span.start);
                (end > 0).then(|| {
                    self.consumed += end as u64;
                    Piece::Bytes(self.held.split_to(end))
                })
            }
        }
    }
}
