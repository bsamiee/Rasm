use core::error::Error;
use core::fmt;
use core::time::Duration;
use std::io;

use jiff::Timestamp;
use reqwest::StatusCode;
use serde::de::DeserializeOwned;
use serde_json::Value;

use crate::provider::StartWindow;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BusyReason {
    Preparing,
    Starting,
    Resuming,
    Stopping,
    IdempotencyInProgress,
    SaveInProgress,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error, strum::IntoStaticStr)]
#[strum(serialize_all = "snake_case")]
pub enum ErrorKind {
    #[strum(serialize = "start_rate_limited")]
    #[error("{}", fmt::from_fn(|formatter| match .window {
        Some(window) => write!(formatter, "the provider's {window} start limit is full"),
        None => formatter.write_str("a provider start limit is full"),
    }))]
    RateLimited { window: Option<StartWindow>, next_start_at: Option<Timestamp>, retry_after: Option<Duration> },
    #[error("too many API requests from this address")]
    RequestRateLimited { retry_after: Option<Duration> },
    #[strum(serialize = "provider_at_capacity")]
    #[error("the provider has no machine available right now")]
    AtCapacity { retry_after: Option<Duration> },
    #[error("{0} on sandboxes running at once is reached")]
    ConcurrencyLimit(&'static str),
    #[error("{0}")]
    Billing(&'static str),
    #[error("not found")]
    NotFound,
    #[strum(serialize = "provider_busy")]
    #[error("the sandbox is busy; retry shortly")]
    Busy { reason: BusyReason, retry_after: Option<Duration> },
    #[error("the sandbox has no running machine")]
    NotRunning,
    #[error("the API key is missing or invalid")]
    Unauthorized,
    #[strum(serialize = "key_scope_forbidden")]
    #[error("the API key {0}")]
    ScopeForbidden(String),
    #[error("the provider refused the request")]
    Forbidden,
    #[error("the request conflicts with the sandbox's state")]
    Conflict,
    #[error("the provider rejected the request")]
    InvalidRequest,
    #[strum(serialize = "provider_error")]
    #[error("the provider failed")]
    Server,
    #[strum(serialize = "connection")]
    #[error("cannot reach the provider")]
    Transport,
    #[error("the provider's answer could not be read")]
    InvalidResponse,
    #[strum(serialize = "provider_unknown_error")]
    #[error("the provider returned an unknown error")]
    Unknown,
}

impl ErrorKind {
    #[must_use]
    pub const fn retry_after(&self) -> Option<Duration> {
        match self {
            Self::RateLimited { retry_after, .. } | Self::RequestRateLimited { retry_after } | Self::AtCapacity { retry_after } | Self::Busy { retry_after, .. } => *retry_after,
            Self::ConcurrencyLimit(_)
            | Self::Billing(_)
            | Self::NotFound
            | Self::NotRunning
            | Self::Unauthorized
            | Self::ScopeForbidden(_)
            | Self::Forbidden
            | Self::Conflict
            | Self::InvalidRequest
            | Self::Server
            | Self::Transport
            | Self::InvalidResponse
            | Self::Unknown => None,
        }
    }

    fn of_status(status: StatusCode) -> Self {
        match status {
            StatusCode::BAD_REQUEST => Self::InvalidRequest,
            StatusCode::UNAUTHORIZED => Self::Unauthorized,
            StatusCode::FORBIDDEN => Self::Forbidden,
            StatusCode::NOT_FOUND => Self::NotFound,
            server if server.is_server_error() => Self::Server,
            _ => Self::Unknown,
        }
    }

    fn of_code(status: StatusCode, code: &str, body: &Value, retry_after: Option<Duration>) -> Self {
        let busy = |reason| Self::Busy { reason, retry_after };
        match code {
            "rate_limited" => Self::RateLimited { window: stated(body, "window").next(), next_start_at: stated(body, "nextStartAt").next(), retry_after },
            "IP_RATE_LIMIT_EXCEEDED" => Self::RequestRateLimited { retry_after },
            "limit_reached" => Self::ConcurrencyLimit("the plan's limit"),
            "member_limit_reached" => Self::ConcurrencyLimit("your organization's limit"),
            "trial_compute_limit_reached" => Self::Billing("the trial's compute time is used"),
            "billing_required" | "credit_required" => Self::Billing("the account needs a payment"),
            "team_member_cap_reached" => Self::Billing("your organization usage cap is used"),
            "no_ready_machine" | "out_of_capacity" | "service_unavailable" => Self::AtCapacity { retry_after },
            "legacy_snapshot" | "snapshot_not_indexed" | "base_image_file" | "inventory_too_large" | "is_symlink" => Self::NotFound,
            "sandbox_restoring" | "sandbox_securing" | "ssh_host_key_unavailable" => busy(BusyReason::Preparing),
            "sandbox_starting" | "desktop_not_ready" => busy(BusyReason::Starting),
            "sandbox_resuming" => busy(BusyReason::Resuming),
            "sandbox_stopping" => busy(BusyReason::Stopping),
            "idempotency_in_progress" => busy(BusyReason::IdempotencyInProgress),
            "save_in_progress" => busy(BusyReason::SaveInProgress),
            "sandbox_direct_failed" if stated(body, "retryable").next() == Some(true) || stated::<String>(body, "message").any(|message| message == "sandbox_restoring") => busy(BusyReason::Preparing),
            "sandbox_direct_failed" => Self::Server,
            "machine_not_running" | "sandbox_not_ready" | "sandbox_unresponsive" => Self::NotRunning,
            "api_key_action_forbidden" => Self::ScopeForbidden(format!("does not allow the action {}", stated::<String>(body, "action").next().unwrap_or_default())),
            "api_key_sandbox_forbidden" => Self::ScopeForbidden("does not cover this sandbox".to_owned()),
            "api_key_expired" => Self::ScopeForbidden("has expired".to_owned()),
            "api_key_org_mismatch" | "api_key_org_forbidden" => Self::ScopeForbidden("cannot act for this organization".to_owned()),
            "account_not_ready" | "resume_failed" | "snapshots_disabled" | "idempotency_key_reused" => Self::Conflict,
            "type_too_small" => Self::InvalidRequest,
            _ => Self::of_status(status),
        }
    }
}

#[derive(Debug)]
pub struct ProviderError {
    kind: ErrorKind,
    source: Option<Box<Cause>>,
}

#[derive(Debug)]
pub struct Refusal {
    pub status: StatusCode,
    pub code: Option<String>,
    pub message: Option<String>,
    pub request_id: Option<String>,
}

impl fmt::Display for ProviderError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{}", self.kind)?;
        self.refusal().map_or(Ok(()), |Refusal { code, message, request_id, .. }| {
            message.as_ref().filter(|message| Some(*message) != code.as_ref()).map_or(Ok(()), |message| write!(formatter, ": {message}"))?;
            code.as_ref().map_or(Ok(()), |code| write!(formatter, " ({code})"))?;
            self.kind.retry_after().map_or(Ok(()), |delay| write!(formatter, "; retry after {}s", delay.as_secs()))?;
            request_id.as_ref().map_or(Ok(()), |id| write!(formatter, " [request {id}]"))
        })
    }
}

impl Error for ProviderError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self.source.as_deref()? {
            Cause::Http(source) => Some(source),
            Cause::Json(source) => Some(source),
            Cause::File(source) => Some(source),
            source @ Cause::UpgradeRefused => Some(source),
            Cause::Refused(_) => None,
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub(super) enum Cause {
    #[error(transparent)]
    Http(reqwest::Error),
    #[error(transparent)]
    Json(serde_json::Error),
    #[error(transparent)]
    File(io::Error),
    #[error("the provider failed to upgrade the sandbox")]
    UpgradeRefused,
    #[error("the provider returned HTTP {}", .0.status)]
    Refused(Refusal),
}

impl ProviderError {
    pub(super) fn refused(status: StatusCode, header: Option<f64>, body: &[u8]) -> Self {
        let body = &serde_json::from_slice(body).unwrap_or_default();
        let retry_after = stated(body, "retryAfterSeconds").chain(stated(body, "retryAfter")).chain(header).next().and_then(|seconds| Duration::try_from_secs_f64(seconds).ok());
        let code = stated::<String>(body, "code").chain(stated(body, "error")).find(|code| !code.is_empty());
        let kind = ErrorKind::of_code(status, code.as_deref().unwrap_or_default(), body, retry_after);
        Self::caused(kind, Cause::Refused(Refusal { status, code, message: stated(body, "message").next(), request_id: stated(body, "requestId").next() }))
    }

    pub(super) fn caused(kind: ErrorKind, source: Cause) -> Self { Self { source: Some(Box::new(source)), ..kind.into() } }

    #[must_use]
    pub const fn kind(&self) -> &ErrorKind { &self.kind }

    #[must_use]
    pub fn refusal(&self) -> Option<&Refusal> {
        match self.source.as_deref()? {
            Cause::Refused(refusal) => Some(refusal),
            Cause::Http(_) | Cause::Json(_) | Cause::File(_) | Cause::UpgradeRefused => None,
        }
    }
}

impl From<&ProviderError> for &'static str {
    fn from(value: &ProviderError) -> Self { (&value.kind).into() }
}

impl From<ErrorKind> for ProviderError {
    fn from(value: ErrorKind) -> Self { Self { kind: value, source: None } }
}

impl From<reqwest::Error> for ProviderError {
    fn from(value: reqwest::Error) -> Self { Self::caused(value.status().map_or(ErrorKind::Transport, ErrorKind::of_status), Cause::Http(value.without_url())) }
}

impl From<serde_json::Error> for ProviderError {
    fn from(value: serde_json::Error) -> Self { Self::caused(ErrorKind::InvalidResponse, Cause::Json(value)) }
}

impl From<io::Error> for ProviderError {
    fn from(value: io::Error) -> Self { Self::caused(ErrorKind::Transport, Cause::File(value)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn stated<T>(body: &Value, name: &str) -> impl Iterator<Item = T>
where T: DeserializeOwned {
    ["", "/error", "/error/details"].into_iter().filter_map(move |level| T::deserialize(body.pointer(level)?.get(name)?).ok())
}
