use core::fmt;

use jiff::SignedDuration;
use rasm_boat::ProviderError;

use crate::state::{Refusal, StateError};
use crate::transport::TransferError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::IsVariant, thiserror::Error, strum::EnumTryAs, strum::IntoStaticStr)]
#[strum(serialize_all = "snake_case")]
pub(crate) enum PoolError {
    #[strum(transparent)]
    #[error(transparent)]
    Provider(#[from] ProviderError),
    #[strum(serialize = "workspace")]
    #[error(transparent)]
    Git(#[from] rasm_worktrees::GitError),
    #[strum(transparent)]
    #[error(transparent)]
    State(#[from] StateError),
    #[strum(transparent)]
    #[error(transparent)]
    Transfer(#[from] TransferError),

    #[error("project {project} has no sandbox named {key}; `navgan status` lists them")]
    NoMember { project: String, key: String },
    #[strum(serialize = "no_member")]
    #[error("this workspace ({workspace}) has no sandbox in project {project}; start one with `navgan start`")]
    NoWorkspaceMember { project: String, workspace: String },
    #[strum(serialize = "no_member")]
    #[error("the server lost its member lease")]
    NoLease,
    #[error("cannot {action} {name}: it is in use by {}; wait for those commands to finish", holders.join(", "))]
    MemberInUse { action: &'static str, name: String, holders: Vec<String> },
    #[strum(serialize = "member_in_use")]
    #[error("{name} belongs to workspace {owner}")]
    OtherWorkspace { name: String, owner: String },
    #[error("{name} is in use by another Navgan process ({}); wait for that command to finish", holders.join(", "))]
    BaseBusy { name: String, holders: Vec<String> },
    #[error(
        "port {port} is already served for this workspace{} (pid {pid}, started {age:#} ago); use it or stop that serve",
        fmt::from_fn(|out| match .url { Some(link) => write!(out, " at {link}"), None => Ok(()) })
    )]
    AlreadyServing { port: u16, url: Option<String>, pid: u32, age: SignedDuration },

    #[strum(serialize = "start_rate_limited")]
    #[error("no start is left: {reason}; the next one is free in about {frees_in:#}")]
    StartsSpent { reason: ProviderError, frees_in: SignedDuration },

    #[strum(serialize = "start_failed")]
    #[error("no sandbox could be started: {message}", message = .0.message)]
    Refused(Refusal),
    #[strum(serialize = "start_timeout")]
    #[error("no sandbox of project {project} was ready within {waited:#} (acquire_wait_seconds): {condition}")]
    NotReady { project: String, waited: SignedDuration, condition: String },
    #[error("sandbox {id} was still starting after {waited:#}")]
    StartTimeout { id: String, waited: SignedDuration },
    #[strum(serialize = "provider_error")]
    #[error("sandbox {id} disappeared while it was being started")]
    Disappeared { id: String },
    #[strum(serialize = "no_member")]
    #[error("{0} is no longer running, and what it held is gone")]
    Ended(String),
    #[error("{name} ({id}) failed to start{}", fmt::from_fn(|out| match .message { Some(detail) => write!(out, ": {detail}"), None => Ok(()) }))]
    MemberFailed { name: String, id: String, message: Option<String> },
    #[is_variant]
    #[error("cannot connect to {id} over SSH, {}", fmt::from_fn(|out| match .condition { Ok(state) => write!(out, "{state}"), Err(error) => write!(out, "{error}") }))]
    SshUnreachable { id: String, source: TransferError, condition: Result<String, Box<ProviderError>> },
    #[is_variant]
    #[error("initializing runner directory on {id} failed: {message}")]
    Ssh { id: String, message: String },
    #[error(
        "{name} cannot be used ({reason}), and neither can {unreachable} of the {tried} other running sandboxes of this machine that were tried: this is an outage at the \
         provider, not a broken sandbox, so nothing was stopped, deleted or created; run the command again later; `navgan status` shows the sandboxes"
    )]
    Outage { name: String, reason: Box<Self>, unreachable: usize, tried: usize },
    #[error("the provider accepted deletion of {name} ({id}), but storage cleanup was unfinished after {waited:#}")]
    DeletionTimeout { name: String, id: String, waited: SignedDuration },
}
