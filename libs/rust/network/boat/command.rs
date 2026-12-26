use core::iter::FusedIterator;
use core::num::NonZero;
use core::time::Duration;
use std::collections::BTreeMap;
use std::io::{self, BufRead as _, BufReader, Split};

use reqwest::Method;
use reqwest::blocking::{RequestBuilder, Response};
use serde::{Deserialize, Serialize};

use crate::client::decode;
use crate::{ProviderError, SandboxClient};

// --- [VALUES] --------------------------------------------------------------------------

const COMMANDS: &str = "commands";

// --- [TYPES] ---------------------------------------------------------------------------

#[serde_with::skip_serializing_none]
#[derive(Clone, Copy, derive_more::Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Command<'input> {
    #[serde(rename = "command")]
    pub text: &'input str,
    pub cwd: Option<&'input str>,
    #[debug(skip)]
    pub env: Option<&'input BTreeMap<&'input str, &'input str>>,
    #[debug(skip)]
    pub stdin: Option<&'input str>,
    pub user: Option<&'input str>,
    pub timeout_seconds: Option<NonZero<u32>>,
}

#[derive(Clone, Copy)]
enum Mode {
    Capture,
    Stream,
    Detach,
}

#[derive(Debug)]
pub struct Detached<'sandbox> {
    pub sandbox: &'sandbox SandboxClient,
    pub id: NonZero<u32>,
    pub history_id: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum State {
    Running,
    Exited,
    Lost,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize, Serialize)]
pub struct Offsets<Position = u64> {
    #[serde(rename = "stdoutOffset")]
    pub stdout: Position,
    #[serde(rename = "stderrOffset")]
    pub stderr: Position,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Output {
    pub stdout: String,
    pub stderr: String,
    pub exit_code: Option<i32>,
    pub signal: Option<String>,
    pub success: bool,
    pub timed_out: Option<bool>,
    #[serde(rename = "commandId")]
    pub history_id: Option<String>,
    #[serde(rename = "status")]
    pub state: Option<State>,
    pub running: Option<bool>,
    pub oom_killed: Option<bool>,
    pub stdout_truncated: Option<bool>,
    pub stderr_truncated: Option<bool>,
    #[serde(flatten)]
    pub offsets: Offsets<Option<u64>>,
    pub stdout_next_offset: Option<u64>,
    pub stderr_next_offset: Option<u64>,
    pub more: Option<bool>,
}

impl Output {
    #[must_use]
    pub fn next_offsets(&self) -> Option<Offsets> { self.stdout_next_offset.zip(self.stderr_next_offset).map(|(stdout, stderr)| Offsets { stdout, stderr }) }
}

impl<'input> Command<'input> {
    #[must_use]
    pub const fn new(text: &'input str) -> Self { Self { text, cwd: None, env: None, stdin: None, user: None, timeout_seconds: None } }

    pub fn execute(&self, sandbox: &SandboxClient, response_timeout: Option<Duration>) -> Result<Output, ProviderError> { decode(&self.send(sandbox, Mode::Capture, response_timeout)?.bytes()?) }

    pub fn stream(&self, sandbox: &SandboxClient, response_timeout: Option<Duration>) -> Result<Stream, ProviderError> {
        self.send(sandbox, Mode::Stream, response_timeout).map(|response| Stream::new(response, Offsets::default()))
    }

    pub fn launch<'sandbox>(&self, sandbox: &'sandbox SandboxClient, response_timeout: Option<Duration>) -> Result<Detached<'sandbox>, ProviderError> {
        #[derive(Deserialize)]
        struct Started {
            #[serde(rename = "processId")]
            id: NonZero<u32>,
            #[serde(rename = "commandId")]
            history_id: Option<String>,
        }
        let Started { id, history_id } = decode(&self.send(sandbox, Mode::Detach, response_timeout)?.bytes()?)?;
        Ok(Detached { sandbox, id, history_id })
    }

    fn send(&self, sandbox: &SandboxClient, mode: Mode, timeout: Option<Duration>) -> Result<Response, ProviderError> {
        #[serde_with::apply(bool => #[serde(skip_serializing_if = "core::ops::Not::not")])]
        #[derive(Serialize)]
        struct Invocation<'input> {
            #[serde(flatten)]
            command: Command<'input>,
            detached: bool,
            stream: bool,
        }
        let detached = matches!(mode, Mode::Detach);
        let command = Self { timeout_seconds: self.timeout_seconds.filter(|_| !detached), ..*self };
        sandbox.client.send(Method::POST, &["sandboxes", &sandbox.id, COMMANDS], |request| with_timeout(request.json(&Invocation { command, detached, stream: matches!(mode, Mode::Stream) }), timeout))
    }
}

impl Detached<'_> {
    pub fn status(&self, offsets: Option<Offsets>, tail_bytes: Option<NonZero<u32>>) -> Result<Output, ProviderError> {
        let path = ["sandboxes", &self.sandbox.id, COMMANDS, &self.id.to_string()];
        self.sandbox.client.request(Method::GET, &path, |request| match offsets {
            Some(from) => request.query(&from),
            None => request.query(&[("tailBytes", tail_bytes)]),
        })
    }

    pub fn attach(&self, offsets: Offsets, response_timeout: Option<Duration>) -> Result<Stream, ProviderError> {
        self.sandbox
            .client
            .send(Method::GET, &["sandboxes", &self.sandbox.id, COMMANDS, &self.id.to_string(), "stream"], |request| with_timeout(request.query(&offsets), response_timeout))
            .map(|response| Stream::new(response, offsets))
    }

    pub fn stop(&self) -> Result<bool, ProviderError> {
        let path = ["sandboxes", &self.sandbox.id, COMMANDS, &self.id.to_string()];
        self.sandbox.client.request(Method::DELETE, &path, core::convert::identity).map(payload!(signaled))
    }
}

#[derive(Debug, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", rename_all_fields = "camelCase")]
pub enum Frame {
    Started {
        #[serde(rename = "commandId")]
        history_id: Option<String>,
    },
    Attached(Offsets),
    Stdout {
        data: String,
        next_offset: Option<u64>,
    },
    Stderr {
        data: String,
        next_offset: Option<u64>,
    },
    Heartbeat,
    Exit {
        exit_code: Option<i32>,
        signal: Option<String>,
        #[serde(rename = "status")]
        state: Option<State>,
        success: Option<bool>,
        timed_out: Option<bool>,
        oom_killed: Option<bool>,
        #[serde(flatten)]
        offsets: Offsets<Option<u64>>,
    },
    Reconnect(Offsets),
    Error {
        #[serde(rename = "error")]
        code: String,
        message: Option<String>,
        retryable: Option<bool>,
        #[serde(flatten)]
        offsets: Offsets<Option<u64>>,
    },
}

#[derive(Debug)]
pub struct Stream {
    frames: Option<Split<BufReader<Response>>>,
    offsets: Offsets,
}

impl Stream {
    fn new(response: Response, offsets: Offsets) -> Self { Self { frames: Some(BufReader::new(response).split(b'\n')), offsets } }

    #[must_use]
    pub const fn offsets(&self) -> Offsets { self.offsets }
}

impl Iterator for Stream {
    type Item = Result<Frame, ProviderError>;

    fn next(&mut self) -> Option<Self::Item> {
        let frame = self
            .frames
            .as_mut()?
            .find(|line| !line.as_ref().is_ok_and(|bytes| bytes.trim_ascii().is_empty()))
            .unwrap_or_else(|| Err(io::Error::new(io::ErrorKind::UnexpectedEof, "command stream ended before its terminal event")))
            .map_err(ProviderError::from)
            .and_then(|line| decode(&line));
        let current = self.offsets;
        let (offsets, open) = match &frame {
            Ok(Frame::Attached(offsets)) => (*offsets, true),
            Ok(Frame::Stdout { next_offset, .. }) => (Offsets { stdout: next_offset.unwrap_or(current.stdout), ..current }, true),
            Ok(Frame::Stderr { next_offset, .. }) => (Offsets { stderr: next_offset.unwrap_or(current.stderr), ..current }, true),
            Ok(Frame::Exit { offsets, .. } | Frame::Error { offsets, .. }) => (Offsets { stdout: offsets.stdout.unwrap_or(current.stdout), stderr: offsets.stderr.unwrap_or(current.stderr) }, false),
            Ok(Frame::Reconnect(offsets)) => (*offsets, false),
            Ok(Frame::Started { .. } | Frame::Heartbeat) => (current, true),
            Err(_) => (current, false),
        };
        self.offsets = offsets;
        drop(self.frames.take_if(|_| !open));
        Some(frame)
    }
}

impl FusedIterator for Stream {}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn with_timeout(request: RequestBuilder, timeout: Option<Duration>) -> RequestBuilder {
    match timeout {
        Some(timeout) => request.timeout(timeout),
        None => request,
    }
}
