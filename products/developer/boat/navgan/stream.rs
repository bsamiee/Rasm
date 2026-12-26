use core::fmt::Display;
use core::{mem, str};
use std::borrow::Cow;
use std::io::{self, Write as _};
use std::path::Path;

use data_encoding::BASE64;
use rasm_processes::streams::{BytePattern, Utf8Chunks};
use serde::Serialize;

use crate::errors::AppError;
use crate::output::Document;
use crate::sync;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Serialize)]
struct Frame<T> {
    r#type: &'static str,
    #[serde(flatten)]
    body: T,
}

#[derive(Serialize)]
#[serde(rename_all = "lowercase")]
enum Chunk<'bytes> {
    Data(&'bytes str),
    Base64(String),
}

#[derive(Serialize)]
struct Event<'event> {
    event: &'event str,
    #[serde(skip_serializing_if = "Option::is_none")]
    urls: Option<&'event [String]>,
}

struct Pipe {
    kind: &'static str,
    held: Vec<u8>,
    utf8: Utf8Chunks,
    line_open: bool,
}

impl Pipe {
    const fn new(kind: &'static str) -> Self { Self { kind, held: Vec::new(), utf8: Utf8Chunks::new(), line_open: false } }

    fn write(&mut self, json: bool, roots: Option<&(BytePattern, Vec<u8>)>, to: impl io::Write, bytes: &[u8], last: bool) {
        let text = self.relocated(roots, bytes, last);
        match json {
            true => chunk(self.kind, &self.utf8.push(text)),
            false => {
                write(to, &text);
                self.line_open = text.last().map_or(self.line_open, |byte| *byte != b'\n');
            }
        }
    }

    fn relocated<'bytes>(&mut self, roots: Option<&(BytePattern, Vec<u8>)>, bytes: &'bytes [u8], last: bool) -> Cow<'bytes, [u8]> {
        roots.map_or(Cow::Borrowed(bytes), |(remote, local)| {
            remote.replace(local, |next| !matches!(next, Some(b'0'..=b'9' | b'A'..=b'Z' | b'a'..=b'z' | b'.' | b'_' | b'-')), &mut self.held, bytes, last)
        })
    }
}

pub(crate) struct Stream {
    pub(crate) json: bool,
    roots: Option<(BytePattern, Vec<u8>)>,
    stdout: Pipe,
    stderr: Pipe,
}

impl Stream {
    pub(crate) const fn new(json: bool) -> Self { Self { json, roots: None, stdout: Pipe::new("stdout"), stderr: Pipe::new("stderr") } }

    pub(crate) fn relocate(&mut self, remote: &str, local: &Path) {
        let local = local.as_os_str().as_encoded_bytes();
        self.roots = (remote.as_bytes() != local).then(|| (BytePattern::new(remote.as_bytes()), local.into()));
    }

    pub(crate) fn note(&mut self, message: impl Display) {
        let gap = mem::take(&mut self.stderr.line_open).then_some("\n").unwrap_or_default();
        drop(writeln!(io::stderr().lock(), "{gap}{}: {message}", env!("CARGO_PKG_NAME")));
    }

    pub(crate) fn ready(&self, urls: &[String]) { self.json.then(|| frame("event", Event { event: "ready", urls: Some(urls) })); }

    pub(crate) fn result(&mut self, document: impl Serialize) { self.end(Ok(document)); }

    pub(crate) fn close(&mut self) {
        self.stdout.write(self.json, self.roots.as_ref(), io::stdout(), &[], true);
        self.stderr.write(self.json, self.roots.as_ref(), io::stderr(), &[], true);
    }

    pub(crate) fn error(&mut self, error: &AppError) { self.end::<()>(Err(error)); }

    fn end<T>(&mut self, outcome: Result<T, &AppError>)
    where T: Serialize {
        self.close();
        outcome.as_ref().err().into_iter().for_each(|error| self.note(format_args!("error: {error}")));
        self.json.then(|| {
            [&mut self.stdout, &mut self.stderr].into_iter().for_each(|pipe| chunk(pipe.kind, &pipe.utf8.finish()));
            frame("result", Document::of(outcome));
        });
    }

    pub(crate) fn stdout(&mut self, bytes: &[u8]) { self.stdout.write(self.json, self.roots.as_ref(), io::stdout(), bytes, false); }

    pub(crate) fn stderr(&mut self, bytes: &[u8]) { self.stderr.write(self.json, self.roots.as_ref(), io::stderr(), bytes, false); }

    pub(crate) fn event(&mut self, event: sync::Event) { self.json.then(|| frame("event", Event { event: &event.to_string(), urls: None })); }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn chunk(kind: &'static str, bytes: &[u8]) {
    match str::from_utf8(bytes) {
        Ok("") => {}
        Ok(text) => frame(kind, Chunk::Data(text)),
        Err(_) => frame(kind, Chunk::Base64(BASE64.encode(bytes))),
    }
}

pub(crate) fn frame(r#type: &'static str, body: impl Serialize) {
    serde_json::to_vec(&Frame { r#type, body }).into_iter().for_each(|mut line| {
        line.push(b'\n');
        write(io::stdout(), &line);
    });
}

fn write(mut to: impl io::Write, bytes: &[u8]) { drop(to.write_all(bytes).and_then(|()| to.flush())); }
