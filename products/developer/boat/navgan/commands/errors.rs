use core::time::Duration;
use std::ffi::OsString;
use std::path::PathBuf;
use std::process::ExitStatus;

use rasm_boat::SandboxState;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error, strum::IntoStaticStr)]
#[strum(serialize_all = "snake_case")]
pub(crate) enum CommandError {
    #[error("no program named {} is on PATH besides this link to {}", program.display(), env!("CARGO_PKG_NAME"))]
    NoProgram { program: OsString },
    #[error("cannot run {}", program.display())]
    NotStarted { program: PathBuf, source: std::io::Error },
    #[strum(serialize = "workspace")]
    #[error("{} is not inside a Git working tree", .0.display())]
    NoWorktree(PathBuf),
    #[strum(serialize = "config")]
    #[error("{revision:?} does not name a local commit")]
    NoCommit { revision: String },
    #[strum(serialize = "config")]
    #[error("environment {environment} does not exist")]
    NoEnvironment { environment: String },

    #[error("the sandbox has no id yet")]
    MemberPending,
    #[error("a setup step failed on {member} ({status}), so {label} did not run. See its output above, or use `{} run` to see which step failed", env!("CARGO_PKG_NAME"))]
    SetupFailed { member: String, status: ExitStatus, label: String },
    #[error("the health answer of the services is not valid")]
    ServiceFailed(#[source] serde_path_to_error::Error<serde_json::Error>),

    #[error(
        "the checkout on {member} has no directory {directory}, so the command did not run; the sync sends tracked and untracked files, \
         not ignored ones: a directory holding only ignored files exists on the sandbox once a command there made it"
    )]
    NoDirectory { member: String, directory: String },
    #[error("the sandbox stopped under the command ({id}, state {state})")]
    SandboxStopped { id: String, state: SandboxState },
    #[strum(serialize = "connection")]
    #[error("the session on {member} ended without a result (ssh exit 255); the sandbox may have stopped")]
    SessionLost { member: String },
    #[error("the runner on {member} ended without a result (exit {code})")]
    RunFailed { member: String, code: i32 },
    #[strum(serialize = "run_failed")]
    #[error("the connection to {connection} was cut before a result arrived")]
    Cut { connection: String },

    #[strum(serialize = "connection")]
    #[error("the forward's SSH connection to {member} ended before the forward was up ({end}); see ssh's message above; the local port may be taken or the sandbox stopped")]
    ForwardLost { member: String, end: ExitStatus },
    #[strum(serialize = "connection")]
    #[error("{gone} is gone and this workspace now uses {member}; run serve again")]
    Replaced { gone: String, member: String },
    #[strum(serialize = "interrupted")]
    #[error("cancelled before the forward was up")]
    ForwardCancelled,

    #[error("sending {} to the sandbox failed", local.display())]
    SendFailed { local: PathBuf },
    #[strum(serialize = "fetch_failed")]
    #[error("{} is not a directory", parent.display())]
    NoFolder { parent: PathBuf },
    #[strum(serialize = "fetch_failed")]
    #[error("no such file or directory on the sandbox: {path}")]
    NoSource { path: String },
    #[strum(serialize = "fetch_failed")]
    #[error("{} already exists; remove it or choose another destination", destination.display())]
    Exists { destination: PathBuf },
    #[error("{step} failed ({status}): {stderr}")]
    FetchFailed { step: String, status: ExitStatus, stderr: String },
    #[strum(serialize = "connection")]
    #[error("{step} failed: ssh lost the sandbox: {stderr}")]
    Unreached { step: String, stderr: String },

    #[error("another process is changing the base of {project}")]
    BaseBusy { project: String },
    #[strum(serialize = "connection")]
    #[error("the connection to the builder ended without a result{}", core::fmt::from_fn(|out| status.map_or(Ok(()), |code| write!(out, " (exit {code})"))))]
    BuilderLost { status: Option<i32> },
    #[strum(serialize = "base_build_failed")]
    #[error("{step} failed on {member} (exit {code})")]
    PrepareFailed { member: String, step: String, code: i32 },
    #[strum(serialize = "base_build_failed")]
    #[error("settling the builder failed ({0}); the base was not changed")]
    Unsettled(ExitStatus),
    #[error("saving {snapshot} failed{}; the previous base, if any, is still in use", core::fmt::from_fn(|out| message.as_ref().map_or(Ok(()), |detail| write!(out, ": {detail}"))))]
    BaseSaveFailed { snapshot: String, message: Option<String> },
    #[strum(serialize = "base_save_failed")]
    #[error("{snapshot} was not ready within {} minutes; the previous base, if any, is still in use", waited.as_secs() / 60)]
    SaveTimeout { snapshot: String, waited: Duration },
    #[error("the base build was interrupted; the base was not changed")]
    Interrupted,
}
