use jiff::SignedDuration;
use rasm_boat::ProviderError;

use crate::state::StateError;
use crate::transport::TransferError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error, strum::IntoStaticStr)]
#[strum(serialize_all = "snake_case")]
pub(crate) enum PoolError {
    #[strum(transparent)]
    #[error(transparent)]
    Provider(#[from] ProviderError),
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
    #[error("port {port} is already served for this workspace{} (pid {pid}, started {age:#} ago); use it or stop that serve", url.as_ref().map_or_default(|url| format!(" at {url}")))]
    AlreadyServing { port: u16, url: Option<String>, pid: u32, age: SignedDuration },

    #[strum(serialize = "start_rate_limited")]
    #[error("no start is left: {reason}; the next one is free in about {frees_in:#}")]
    StartsSpent { reason: String, frees_in: SignedDuration },

    #[strum(serialize = "start_failed")]
    #[error("no sandbox could be started: {0}")]
    Refused(String),
    #[strum(serialize = "start_timeout")]
    #[error("no sandbox of project {project} was ready within {waited:#} (acquire_wait_seconds): {condition}; it still starts, and the next command takes it")]
    NotReady { project: String, waited: SignedDuration, condition: String },
    #[strum(serialize = "provider_error")]
    #[error("sandbox {0} disappeared while it was being started")]
    Disappeared(String),
    #[strum(serialize = "no_member")]
    #[error("{0} is no longer running, and what it held is gone")]
    Ended(String),
    #[error("{name} ({id}) is in the error state{}", message.as_ref().map_or_default(|message| format!(": {message}")))]
    MemberFailed { name: String, id: String, message: Option<String> },
    #[error("cannot connect to {id} over SSH: {message}; {condition}")]
    SshUnreachable { id: String, message: String, condition: String },
    #[error("initializing runner directory on {id} failed: {message}")]
    Ssh { id: String, message: String },
    #[error(
        "{name} cannot be used ({reason}), and neither can {unreachable} of the {tried} other running sandboxes of this machine that were tried: this is an outage at the \
         provider, not a broken sandbox, so nothing was stopped, deleted or created; run the command again later; `navgan status` shows the sandboxes"
    )]
    Outage { name: String, reason: String, unreachable: usize, tried: usize },
    #[error("the provider accepted the deletion of {name} ({id}) but the sandbox is still there after {waited:#}; run the command again later to finish")]
    DeletionTimeout { name: String, id: String, waited: SignedDuration },
}

impl PoolError {
    pub(super) const fn is_unusable(&self) -> bool { matches!(self, Self::SshUnreachable { .. } | Self::Ssh { .. }) }
}
