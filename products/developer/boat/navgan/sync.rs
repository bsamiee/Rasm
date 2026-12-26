use core::iter;
use core::time::Duration;
use std::path::Path;
use std::process::{Output, Stdio};

use gix_hash::ObjectId;
use rasm_worktrees::History;
use serde_with::{DisplayFromStr, serde_as};

use crate::errors::AppError;
use crate::runner::{EXIT_MISSING, Host};
use crate::transport::{TransferError, captured};

// --- [MODULES] -------------------------------------------------------------------------

mod credentials;
mod detached;
mod exchange;
mod mirror;

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const DEFAULT_REMOTE: &str = "origin";
pub(crate) const DEFAULT_BRANCHES: &[&str] = &["main", "master"];

// --- [TYPES] ---------------------------------------------------------------------------

#[serde_as]
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
#[serde(default)]
pub(crate) struct MirrorState {
    pub(crate) mode: History,
    #[serde_as(as = "Vec<DisplayFromStr>")]
    pub(crate) known: Vec<ObjectId>,
    #[serde_as(as = "Vec<DisplayFromStr>")]
    pub(crate) shallow: Vec<ObjectId>,
    pub(crate) refs_digest: Option<String>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn arguments(mode: &str, project: &str, named: impl IntoIterator<Item = (&'static str, Option<String>)>) -> Vec<String> {
    let named = named.into_iter().filter_map(|(name, value)| Some(format!("{name}={}", value?)));
    iter::chain([mode, project].map(str::to_owned), named).collect()
}

pub(crate) fn invoke(host: &Host, args: &[String], target: Option<&Path>, limit: Duration) -> Result<Output, AppError> {
    let step = format!("the runner's {} step", args[0]);
    let run = || {
        let file = target.map(fs_err::File::create).transpose().map_err(TransferError::io("opening the command output"))?;
        let stdout = file.map_or_else(Stdio::piped, |file| file.into_file().into());
        captured(host.command(args), stdout, &[], &step, limit)
    };
    let output = run()?;
    match output.status.code() {
        Some(EXIT_MISSING) => host.install().and_then(|()| Ok(run()?)),
        _ => Ok(output),
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use credentials::RunCredentials;
pub(crate) use exchange::{CancelProbe, CancelState, Event, Sink, Timing};
pub(crate) use mirror::{Caller, LogSink, MirrorRequest, Outcome, PackRoute, Reconnect, RunEnd, RunInput, RunMode, fetch_patch, mirror, run_command};
