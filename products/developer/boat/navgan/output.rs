use core::fmt::Display;
use core::ops::AddAssign;
use core::time::Duration;
use std::error::Report;
use std::io::{self, Write as _};

use serde::{Deserialize, Serialize};
use tokio::time::Instant;

use crate::errors::AppError;
use crate::state::Member;
use crate::stream::{self, FrameKind};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, Default)]
pub(crate) enum Output {
    #[default]
    Text,
    Json,
    Frames,
}

impl Output {
    pub(crate) const fn is_json(self) -> bool { !matches!(self, Self::Text) }

    pub(crate) fn report(self, document: impl Serialize, text: impl FnOnce()) {
        match self {
            Self::Text => text(),
            Self::Json | Self::Frames => print(&Document::of(Ok(document))),
        }
    }

    pub(crate) fn error(self, error: &AppError) {
        match self {
            Self::Frames => stream::frame(FrameKind::Result, Document::<()>::of(Err(error))),
            Self::Json => print(&Document::<()>::of(Err(error))),
            Self::Text => {}
        }
        note(format_args!("error: {error}"));
    }
}

#[derive(Serialize)]
pub(crate) struct Document<'error, T> {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<&'error AppError>,
    #[serde(flatten)]
    body: Option<T>,
}

impl<'error, T> Document<'error, T> {
    pub(crate) fn of(outcome: Result<T, &'error AppError>) -> Self { Self { ok: outcome.is_ok(), error: outcome.as_ref().err().copied(), body: outcome.ok() } }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, PartialOrd, Serialize, derive_more::Display)]
#[display("{_0:.1}s")]
pub(crate) struct Seconds(f64);

impl Seconds {
    pub(crate) fn since(start: Instant) -> Self { start.elapsed().into() }

    pub(crate) const fn value(self) -> f64 { self.0 }
}

impl AddAssign<Duration> for Seconds {
    fn add_assign(&mut self, rhs: Duration) { *self = (self.0 + rhs.as_secs_f64()).into(); }
}

impl From<f64> for Seconds {
    fn from(value: f64) -> Self { Self((value * 1000.0).round() / 1000.0) }
}

impl From<Duration> for Seconds {
    fn from(value: Duration) -> Self { value.as_secs_f64().into() }
}

#[derive(Clone, Copy, Serialize, derive_more::Display)]
#[display("{name} ({})", id.unwrap_or("pending"))]
pub(crate) struct Named<'member> {
    name: &'member str,
    id: Option<&'member str>,
}

impl<'member> From<&'member Member> for Named<'member> {
    fn from(value: &'member Member) -> Self { Self { name: &value.name, id: value.id.as_deref() } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn decode<'input, T>(input: &'input [u8]) -> Result<T, serde_path_to_error::Error<serde_json::Error>>
where T: Deserialize<'input> {
    let mut decoder = serde_json::Deserializer::from_slice(input);
    let value = serde_path_to_error::deserialize(&mut decoder)?;
    decoder.end().map(|()| value).map_err(|source| serde_path_to_error::Error::new(serde_path_to_error::Track::new().path(), source))
}

pub(crate) fn note(message: impl Display) {
    writeln!(io::stderr().lock(), "{}: {message}", env!("CARGO_PKG_NAME")).unwrap_or_else(|source| tracing::debug!(error = %Report::new(&source), "cannot write diagnostics"));
}

pub(crate) fn text(text: impl Display) { writeln!(io::stdout().lock(), "{text}").unwrap_or_else(|source| tracing::debug!(error = %Report::new(&source), "cannot write output")); }

fn print(document: &impl Serialize) { serde_json::to_string_pretty(document).map_or_else(note, text); }
