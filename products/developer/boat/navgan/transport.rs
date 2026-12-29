use core::fmt;
use core::net::SocketAddr;
use core::time::Duration;
use std::borrow::Cow;
use std::io;
use std::process::{Command, ExitStatus, Output, Stdio};

use rasm_processes::capture;
use rasm_ssh::forward::{Direction, Forward, PortInUse};
use rasm_ssh::{Configuration, HostKeys, KeyError, Multiplexing, Target, ed25519};

use crate::errors::AppError;
use crate::paths::Paths;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error, strum::IntoStaticStr)]
#[strum(serialize_all = "snake_case")]
pub(crate) enum TransferError {
    #[error("{step} timed out after {}s", limit.as_secs())]
    StepTimeout { step: String, limit: Duration },
    #[error("{timeout}; {condition}")]
    DegradedTimeout { timeout: AppError, condition: String },
    #[error("{step} failed")]
    Io { step: String, source: io::Error },
    #[error("{step} failed ({status}): {stderr}")]
    Ssh { step: String, status: ExitStatus, stderr: String },
    #[error("cannot listen on {address} on this machine: {error}; stop what uses the port, or forward from another local port")]
    PortInUse { address: SocketAddr, error: io::Error },
    #[error("the SSH connection to the sandbox failed before the sync finished")]
    Connection,
    #[error("the download held {received} bytes, expected {expected}")]
    Incomplete { received: u64, expected: u64 },
    #[error("the runner or the project's spec is still missing on the sandbox after uploading them")]
    #[strum(serialize = "sync_failed")]
    RunnerMissing,
    #[error("the sandbox could not take in a full pack of this repository")]
    #[strum(serialize = "sync_failed")]
    PackRefused,
    #[error("the runner ended without reporting a result{}", fmt::from_fn(|out| status.map_or(Ok(()), |code| write!(out, " (exit {code})"))))]
    #[strum(serialize = "sync_failed")]
    NoResult { status: Option<i32> },
    #[error("command exited with status {code}, but the runner did not finish cleanup within {}s", limit.as_secs())]
    #[strum(serialize = "run_failed")]
    Cleanup { code: u8, limit: Duration },
    #[error("command lost: the sandbox could not provide the remaining output and exit status; the command was not restarted")]
    #[strum(serialize = "run_failed")]
    CommandLost,
}

impl TransferError {
    pub(crate) fn io(step: impl Into<String>) -> impl FnOnce(io::Error) -> Self { move |source| Self::Io { step: step.into(), source } }
}

impl From<PortInUse> for TransferError {
    fn from(value: PortInUse) -> Self { Self::PortInUse { address: value.address, error: value.source } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn sandbox(paths: &Paths, id: &str) -> Target {
    Target { alias: id.to_owned(), config: paths.ssh_config_file(id), socket: paths.control.join(id), control_timeout: Duration::from_secs(5), probe_timeout: Duration::from_secs(30) }
}

pub(crate) fn configure(paths: &Paths, target: &Target, (address, user): &(SocketAddr, String)) -> Result<(), TransferError> {
    target
        .configure(Configuration {
            address: *address,
            user,
            identity: &paths.ssh_key_file(),
            host_keys: HostKeys::Ephemeral,
            persist: Duration::from_hours(1),
            keepalive: Some((Duration::from_secs(5), 3)),
            connect_timeout: Some(Duration::from_secs(15)),
        })
        .map_err(TransferError::io(format!("writing {}", target.config.display())))
}

pub(crate) fn ensure_key(paths: &Paths) -> Result<String, TransferError> {
    const STEP: &str = "generating the SSH key";
    ed25519(&paths.ssh_key_file(), crate::SERVICE, Duration::from_secs(30)).map_err(|error| match error {
        KeyError::Io(source) => TransferError::io(STEP)(source),
        KeyError::Read { path, source } => TransferError::io(format!("reading {}", path.display()))(source),
        KeyError::Timeout(limit) => TransferError::StepTimeout { step: STEP.to_owned(), limit },
        KeyError::Refused { status, stderr } => TransferError::Ssh { step: STEP.to_owned(), status, stderr },
    })
}

pub(crate) fn run(target: &Target, script: &str, stdout: Stdio, input: &[u8], step: &str, limit: Duration) -> Result<Output, TransferError> {
    captured(target.script(Multiplexing::Shared, script), stdout, input, step, limit)
}

pub(crate) fn run_quiet(target: &Target, script: &str) -> Result<Output, TransferError> {
    output(target.script(Multiplexing::Configured, script), &[], "running SSH control command", Duration::from_secs(30))
}

pub(crate) fn output(command: Command, input: &[u8], step: &str, limit: Duration) -> Result<Output, TransferError> { captured(command, Stdio::piped(), input, step, limit) }

pub(crate) fn captured(command: Command, stdout: Stdio, input: &[u8], step: &str, limit: Duration) -> Result<Output, TransferError> {
    capture(command, stdout, input, limit).map_err(TransferError::io(step))?.ok_or_else(|| TransferError::StepTimeout { step: step.to_owned(), limit })
}

pub(crate) fn completed(reply: &Output, step: impl Into<String>) -> Result<(), TransferError> {
    reply.status.success().ok_or_else(|| TransferError::Ssh { step: step.into(), status: reply.status, stderr: text(&reply.stderr) })
}

pub(crate) fn forward_url(forward: &Forward) -> String { format!("http://{}", forward.listen_address()) }

pub(crate) fn forwarding(forward: &Forward) -> impl fmt::Display {
    fmt::from_fn(move |formatter| {
        let Forward { direction, bind, listen, target, .. } = forward;
        match direction {
            Direction::Local => write!(formatter, "{bind}:{listen} -> sandbox port {target}"),
            Direction::Reverse => write!(formatter, "sandbox {bind}:{listen} -> local port {target}"),
        }
    })
}

pub(crate) fn text(bytes: &[u8]) -> String { String::from_utf8_lossy(bytes).trim().to_owned() }

pub(crate) fn shell_quote(value: &str) -> Cow<'_, str> {
    match shlex::try_quote(value) {
        Ok(quoted) => quoted,
        Err(shlex::QuoteError::Nul) => Cow::Owned(shell_quote(&value.replace('\0', "")).into_owned()),
        Err(error) => {
            crate::output::note(error);
            Cow::Borrowed("''")
        }
    }
}
