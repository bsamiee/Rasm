use core::time::Duration;
use std::process::Output;

use rasm_worktrees::{History, Storage};

use crate::SERVICE;
use crate::errors::AppError;
use crate::runner::{EXIT_MISSING, Host};
use crate::transport::output;

// --- [MODULES] -------------------------------------------------------------------------

mod credentials;
mod detached;
mod exchange;
mod mirror;

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const STORAGE: Storage<'static> = Storage::new(SERVICE);
pub(crate) const DEFAULT_REMOTE: &str = "origin";
pub(crate) const DEFAULT_BRANCHES: &[&str] = &["main", "master"];

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
#[serde(default)]
pub(crate) struct Held {
    pub(crate) mode: History,
    pub(crate) known: Vec<String>,
    pub(crate) refs_digest: Option<String>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn arguments(mode: &str, project: &str, named: impl IntoIterator<Item = (&'static str, Option<String>)>) -> Vec<String> {
    let named = named.into_iter().filter_map(|(name, value)| Some(format!("{name}={}", value?)));
    [mode, project].map(str::to_owned).into_iter().chain(named).collect()
}

pub(crate) fn invoke(host: &Host, args: &[String], input: &[u8], limit: Duration) -> Result<(Output, bool), AppError> {
    let step = format!("the runner's {} step", args[0]);
    let run = || output(host.command(args), input, &step, limit);
    match run()? {
        missing if missing.status.code() == Some(EXIT_MISSING) => host.install().and_then(|()| Ok((run()?, true))),
        ran => Ok((ran, false)),
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use credentials::{RunCredentials, TokenSource};
pub(crate) use exchange::{CancelProbe, CancelState, Event, Sink, Timing};
pub(crate) use mirror::{Caller, FetchedPatch, LogSink, MirrorRequest, Outcome, PackRoute, Reconnect, RunEnd, RunInput, RunMode, fetch_patch, mirror, run_command};
