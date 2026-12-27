use core::fmt::Display;
use core::{mem, str};
use std::borrow::Cow;
use std::error::Report;
use std::io;
use std::path::Path;

use data_encoding::BASE64;
use rasm_processes::streams::{BytePattern, Utf8Chunks};
use serde::Serialize;

use crate::errors::AppError;
use crate::output::{self, Document};
use crate::runs;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Serialize)]
struct Frame<T> {
    r#type: FrameKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    shard: Option<&'static str>,
    #[serde(flatten)]
    body: T,
}

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum FrameKind {
    Stdout,
    Stderr,
    Event,
    Result,
    Shard,
}

#[derive(Serialize)]
#[serde(rename_all = "lowercase")]
enum Chunk<'bytes> {
    Data(&'bytes str),
    Base64(String),
}

#[derive(Serialize)]
struct Notification<'event> {
    event: &'event str,
    #[serde(skip_serializing_if = "Option::is_none")]
    urls: Option<&'event [String]>,
}

struct Pipe {
    kind: FrameKind,
    held: Vec<u8>,
    utf8: Option<Utf8Chunks>,
    line_open: bool,
}

impl Pipe {
    fn new(kind: FrameKind, json: bool) -> Self { Self { kind, held: Vec::new(), utf8: json.then(Utf8Chunks::new), line_open: false } }

    fn write(&mut self, roots: Option<&(BytePattern, Vec<u8>)>, to: impl io::Write, bytes: &[u8], last: bool) {
        let text = roots.map_or(Cow::Borrowed(bytes), |(remote, local)| {
            remote.replace(local, |next| !matches!(next, Some(b'0'..=b'9' | b'A'..=b'Z' | b'a'..=b'z' | b'.' | b'_' | b'-')), &mut self.held, bytes, last)
        });
        match &mut self.utf8 {
            Some(utf8) => {
                chunk(self.kind, &utf8.push(text));
                last.then(|| chunk(self.kind, &utf8.finish()));
            }
            None => {
                write(to, &text);
                self.line_open = text.last().map_or(self.line_open, |&byte| byte != b'\n');
            }
        }
    }
}

pub(crate) struct Stream {
    pub(crate) json: bool,
    roots: Option<(BytePattern, Vec<u8>)>,
    stdout: Pipe,
    stderr: Pipe,
}

impl Stream {
    pub(crate) fn new(json: bool) -> Self { Self { json, roots: None, stdout: Pipe::new(FrameKind::Stdout, json), stderr: Pipe::new(FrameKind::Stderr, json) } }

    pub(crate) fn relocate(&mut self, remote: &str, local: &Path) {
        let local = local.as_os_str().as_encoded_bytes();
        self.roots = (remote.as_bytes() != local).then(|| (BytePattern::new(remote.as_bytes()), local.into()));
    }

    pub(crate) fn note(&mut self, message: impl Display) {
        mem::take(&mut self.stderr.line_open).then(|| write(io::stderr(), b"\n"));
        output::note(message);
    }

    pub(crate) fn ready(&self, urls: &[String]) { self.json.then(|| frame(FrameKind::Event, Notification { event: "ready", urls: Some(urls) })); }

    pub(crate) fn result(&mut self, document: impl Serialize) { self.end(Ok(document)); }

    pub(crate) fn close(&mut self) {
        self.stdout.write(self.roots.as_ref(), io::stdout(), &[], true);
        self.stderr.write(self.roots.as_ref(), io::stderr(), &[], true);
    }

    pub(crate) fn error(&mut self, error: &AppError) { self.end::<()>(Err(error)); }

    fn end<T>(&mut self, outcome: Result<T, &AppError>)
    where T: Serialize {
        self.close();
        outcome.as_ref().err().into_iter().for_each(|error| self.note(format_args!("error: {error}")));
        self.json.then(|| frame(FrameKind::Result, Document::of(outcome)));
    }

    pub(crate) fn stdout(&mut self, bytes: &[u8]) { self.stdout.write(self.roots.as_ref(), io::stdout(), bytes, false); }

    pub(crate) fn stderr(&mut self, bytes: &[u8]) { self.stderr.write(self.roots.as_ref(), io::stderr(), bytes, false); }

    pub(crate) fn event(&self, event: impl Display) { self.json.then(|| frame(FrameKind::Event, Notification { event: &event.to_string(), urls: None })); }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn chunk(kind: FrameKind, bytes: &[u8]) {
    match str::from_utf8(bytes) {
        Ok("") => {}
        Ok(text) => frame(kind, Chunk::Data(text)),
        Err(_) => frame(kind, Chunk::Base64(BASE64.encode(bytes))),
    }
}

pub(crate) fn frame(kind: FrameKind, body: impl Serialize) {
    let shard = runs::shard().unwrap_or_else(|error| {
        tracing::debug!(error = %Report::new(&error), "cannot include the shard identifier");
        None
    });
    let r#type = match kind {
        FrameKind::Result => shard.map_or(FrameKind::Result, |_| FrameKind::Shard),
        FrameKind::Stdout | FrameKind::Stderr | FrameKind::Event | FrameKind::Shard => kind,
    };
    match serde_json::to_vec(&Frame { r#type, shard, body }) {
        Ok(mut line) => {
            line.push(b'\n');
            write(io::stdout().lock(), &line);
        }
        Err(error) => output::note(error),
    }
}

fn write(mut to: impl io::Write, bytes: &[u8]) { to.write_all(bytes).and_then(|()| to.flush()).unwrap_or_else(output::note); }
