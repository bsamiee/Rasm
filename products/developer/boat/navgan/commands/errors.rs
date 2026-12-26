use core::time::Duration;
use std::path::PathBuf;
use std::process::ExitStatus;

use rasm_boat::SandboxState;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error, strum::IntoStaticStr)]
#[strum(serialize_all = "snake_case")]
pub(crate) enum CommandError {
    #[error("no program named {0} is on PATH besides this link to {engine}", engine = env!("CARGO_PKG_NAME"))]
    NoProgram(String),
    #[error("cannot run {}", program.display())]
    NotStarted { program: PathBuf, source: std::io::Error },
    #[strum(serialize = "config")]
    #[error("{0:?} does not name a local commit")]
    NoCommit(String),
    #[strum(serialize = "config")]
    #[error("environment {0} does not exist")]
    NoEnvironment(String),

    #[error("the sandbox has no id yet")]
    MemberPending,
    #[error("a setup step failed on {member} ({status}), so {label} did not run. See its output above, or use `{} run` to see which step failed", env!("CARGO_PKG_NAME"))]
    SetupFailed { member: String, status: ExitStatus, label: String },
    #[error("the health answer of the services is not valid")]
    ServiceFailed(#[source] serde_json::Error),

    #[error(
        "the checkout on {member} has no directory {directory}, so the command did not run; the sync sends tracked and untracked files, \
         not ignored ones: a directory holding only ignored files exists on the sandbox once a command there made it"
    )]
    NoDirectory { member: String, directory: String },
    #[error("the sandbox stopped under the command ({id}, state {state})")]
    SandboxStopped { id: String, state: SandboxState },
    #[strum(serialize = "connection")]
    #[error("the session on {0} ended without a result (ssh exit 255); the sandbox may have stopped")]
    SessionLost(String),
    #[error("the runner on {member} ended without a result (exit {code})")]
    RunFailed { member: String, code: i32 },
    #[strum(serialize = "run_failed")]
    #[error("the connection to {0} was cut before a result arrived")]
    Cut(String),

    #[strum(serialize = "connection")]
    #[error("the forward's SSH connection to {member} ended before the forward was up ({end}); see ssh's message above; the local port may be taken or the sandbox stopped")]
    ForwardLost { member: String, end: String },
    #[strum(serialize = "connection")]
    #[error("{gone} is gone and this workspace now uses {member}; run serve again")]
    Replaced { gone: String, member: String },
    #[strum(serialize = "interrupted")]
    #[error("cancelled before the forward was up")]
    ForwardCancelled,

    #[error("sending {} to the sandbox failed", .0.display())]
    SendFailed(PathBuf),
    #[strum(serialize = "fetch_failed")]
    #[error("{} is not a directory", .0.display())]
    NoFolder(PathBuf),
    #[strum(serialize = "fetch_failed")]
    #[error("no such file or directory on the sandbox: {0}")]
    NoSource(String),
    #[strum(serialize = "fetch_failed")]
    #[error("{} already exists; remove it or choose another destination", .0.display())]
    Exists(PathBuf),
    #[error("{step} failed ({status}): {stderr}")]
    FetchFailed { step: String, status: ExitStatus, stderr: String },
    #[strum(serialize = "connection")]
    #[error("{step} failed: ssh lost the sandbox: {stderr}")]
    Unreached { step: String, stderr: String },

    #[error("another process is changing the base of {0}")]
    BaseBusy(String),
    #[strum(serialize = "connection")]
    #[error("the connection to the builder ended without a result{}", status.map_or_default(|status| format!(" (exit {status})")))]
    BuilderLost { status: Option<i32> },
    #[strum(serialize = "base_build_failed")]
    #[error("{step} failed on {member} (exit {code})")]
    PrepareFailed { member: String, step: String, code: i32 },
    #[strum(serialize = "base_build_failed")]
    #[error("settling the builder failed ({0}); the base was not changed")]
    Unsettled(ExitStatus),
    #[error("saving {snapshot} failed{}; the previous base, if any, is still in use", message.as_ref().map_or_default(|message| format!(": {message}")))]
    BaseSaveFailed { snapshot: String, message: Option<String> },
    #[strum(serialize = "base_save_failed")]
    #[error("{snapshot} was not ready within {} minutes; the previous base, if any, is still in use", waited.as_secs() / 60)]
    SaveTimeout { snapshot: String, waited: Duration },
    #[error("the base build was interrupted; the base was not changed")]
    Interrupted,
}
