use core::num::ParseFloatError;
use core::time::{Duration, TryFromFloatSecsError};
use core::{fmt, iter};
use std::io;

use jiff::Timestamp;
use reqwest::StatusCode;
use reqwest::blocking::Response;
use reqwest::header::{RETRY_AFTER, ToStrError};
use serde::Deserialize;

use crate::account::{EnvironmentUpgrade, StartWindow};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, strum::EnumString)]
#[strum(serialize_all = "snake_case")]
pub enum BusyReason {
    #[strum(serialize = "sandbox_restoring", serialize = "sandbox_securing", serialize = "ssh_host_key_unavailable")]
    Preparing,
    #[strum(serialize = "sandbox_starting", serialize = "desktop_not_ready", serialize = "browser_not_ready")]
    Starting,
    #[strum(serialize = "sandbox_resuming")]
    Resuming,
    #[strum(serialize = "sandbox_stopping")]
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
    RateLimited { window: Option<StartWindow> },
    #[error("too many API requests from this address")]
    RequestRateLimited,
    #[strum(serialize = "provider_at_capacity")]
    #[error("the provider has no machine available right now")]
    AtCapacity,
    #[error("the plan's limit on sandboxes running at once is reached")]
    ConcurrencyLimit,
    #[strum(serialize = "concurrency_limit")]
    #[error("your organization's limit on sandboxes running at once is reached")]
    MemberLimit,
    #[error("the account needs a payment")]
    Billing,
    #[strum(serialize = "billing")]
    #[error("the trial's compute time is used")]
    TrialLimit,
    #[strum(serialize = "billing")]
    #[error("your organization usage cap is used")]
    MemberCap,
    #[error("not found")]
    NotFound,
    #[error("saving {name} failed{}", fmt::from_fn(|formatter| message.as_ref().map_or(Ok(()), |detail| write!(formatter, ": {detail}"))))]
    SaveFailed { name: String, message: Option<String> },
    #[error("the snapshot has no downloadable data at this path")]
    SnapshotUnavailable,
    #[strum(serialize = "provider_busy")]
    #[error("the sandbox is busy; retry shortly")]
    Busy { reason: BusyReason },
    #[error("the sandbox has no running machine")]
    NotRunning,
    #[error("the API key is missing or invalid")]
    Unauthorized,
    #[strum(serialize = "key_scope_forbidden")]
    #[error("the API key does not allow the action {0}")]
    ActionForbidden(String),
    #[strum(serialize = "key_scope_forbidden")]
    #[error("the API key does not cover this sandbox")]
    SandboxForbidden,
    #[strum(serialize = "key_scope_forbidden")]
    #[error("the API key has expired")]
    KeyExpired,
    #[strum(serialize = "key_scope_forbidden")]
    #[error("the API key cannot act for this organization")]
    OrganizationForbidden,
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

impl From<StatusCode> for ErrorKind {
    fn from(value: StatusCode) -> Self {
        match value {
            StatusCode::UNAUTHORIZED => Self::Unauthorized,
            StatusCode::PAYMENT_REQUIRED => Self::Billing,
            StatusCode::FORBIDDEN => Self::Forbidden,
            StatusCode::NOT_FOUND => Self::NotFound,
            StatusCode::CONFLICT => Self::Conflict,
            StatusCode::TOO_MANY_REQUESTS => Self::RequestRateLimited,
            status => match status.as_u16() {
                400..=499 => Self::InvalidRequest,
                500..=599 => Self::Server,
                _ => Self::Unknown,
            },
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ProviderError {
    #[error(transparent)]
    Failure(#[from] ErrorKind),
    #[error("{kind}")]
    Http { kind: ErrorKind, source: reqwest::Error },
    #[error("{}", ErrorKind::InvalidResponse)]
    Decode(#[from] serde_path_to_error::Error<serde_json::Error>),
    #[error("{}", ErrorKind::Transport)]
    File(#[from] io::Error),
    #[error("the sandbox environment upgrade failed: {0}")]
    UpgradeRefused(Box<EnvironmentUpgrade>),
    #[error(transparent)]
    Refused(Box<Refusal>),
}

#[derive(Debug, thiserror::Error)]
pub enum RetryError {
    #[error(transparent)]
    Header(#[from] ToStrError),
    #[error(transparent)]
    Number(#[from] ParseFloatError),
    #[error(transparent)]
    Duration(#[from] TryFromFloatSecsError),
}

#[derive(Debug, thiserror::Error)]
pub struct Refusal {
    pub kind: ErrorKind,
    pub status: StatusCode,
    pub code: Option<String>,
    pub message: Option<String>,
    pub request_id: Option<String>,
    pub retry_after: Option<Duration>,
    pub next_start_at: Option<Timestamp>,
    pub retryable: Option<bool>,
    pub retry_error: Option<RetryError>,
    #[source]
    pub body_error: Option<reqwest::Error>,
}

impl fmt::Display for Refusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.kind)?;
        self.message.as_deref().filter(|&message| Some(message) != self.code.as_deref()).map_or(Ok(()), |message| write!(f, ": {message}"))?;
        self.code.as_ref().map_or(Ok(()), |code| write!(f, " ({code})"))?;
        self.retry_after.map_or(Ok(()), |delay| write!(f, "; retry after {}s", delay.as_secs_f64()))?;
        self.retry_error.as_ref().map_or(Ok(()), |error| write!(f, "; invalid retry delay: {error}"))?;
        self.request_id.as_ref().map_or(Ok(()), |id| write!(f, " [request {id}]"))
    }
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Detail {
    Code(String),
    Fields(Box<Fields>),
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Fields {
    code: Option<String>,
    error: Option<Detail>,
    details: Option<Box<Self>>,
    message: Option<String>,
    request_id: Option<String>,
    retry_after_seconds: Option<f64>,
    retry_after: Option<f64>,
    retryable: Option<bool>,
    window: Option<StartWindow>,
    next_start_at: Option<Timestamp>,
    action: Option<String>,
}

impl ProviderError {
    pub(super) fn refused(response: Response) -> Self {
        let status = response.status();
        let seconds = |value| Duration::try_from_secs_f64(value).map_err(RetryError::from);
        let header = response.headers().get(RETRY_AFTER).map(|header| seconds(header.to_str()?.parse()?));
        let (body, body_error) = match response.json::<Fields>() {
            Ok(body) => (Some(body), None),
            Err(error) => (None, Some(error.without_url())),
        };
        let outer = body.as_ref();
        let (inner, legacy_code) = match outer.and_then(|field| field.error.as_ref()) {
            Some(Detail::Fields(fields)) => (Some(fields.as_ref()), None),
            Some(Detail::Code(code)) => (None, Some(code.as_str())),
            None => (None, None),
        };
        let fields = [outer, inner, inner.and_then(|field| field.details.as_deref()), outer.and_then(|field| field.details.as_deref())];
        let read = || fields.into_iter().flatten();
        let text = |field: fn(&Fields) -> Option<&str>| read().filter_map(field).find(|value| !value.is_empty()).map(str::to_owned);
        let code =
            iter::chain([outer.and_then(|field| field.code.as_deref()), legacy_code].into_iter().flatten(), read().skip(1).filter_map(|field| field.code.as_deref())).find(|code| !code.is_empty());
        let message = text(|field| field.message.as_deref());
        let request_id = text(|field| field.request_id.as_deref());
        let body_delays = read().flat_map(|field| [field.retry_after_seconds, field.retry_after]).flatten().map(seconds);
        let (retry_after, retry_error) = iter::chain(header, body_delays).fold((None, None), |(longest, problem), hint| match hint {
            Ok(delay) => (longest.max(Some(delay)), problem),
            Err(error) => (longest, problem.or(Some(error))),
        });
        let retryable = read().filter_map(|field| field.retryable).min();
        let kind = match (code, status, retryable) {
            (Some("rate_limited"), ..) => ErrorKind::RateLimited { window: read().find_map(|field| field.window) },
            (Some("IP_RATE_LIMIT_EXCEEDED"), ..) => ErrorKind::RequestRateLimited,
            (Some("account_not_ready" | "resume_failed" | "snapshots_disabled" | "idempotency_key_reused"), ..) => ErrorKind::Conflict,
            (Some("type_too_small"), ..) => ErrorKind::InvalidRequest,
            (Some("limit_reached"), ..) => ErrorKind::ConcurrencyLimit,
            (Some("member_limit_reached"), ..) => ErrorKind::MemberLimit,
            (Some("trial_compute_limit_reached"), ..) => ErrorKind::TrialLimit,
            (Some("billing_required" | "credit_required"), ..) => ErrorKind::Billing,
            (Some("team_member_cap_reached"), ..) => ErrorKind::MemberCap,
            (Some("no_ready_machine"), StatusCode::SERVICE_UNAVAILABLE, _) => ErrorKind::AtCapacity,
            (Some("legacy_snapshot" | "snapshot_not_indexed" | "base_image_file" | "inventory_too_large" | "is_symlink"), StatusCode::CONFLICT, _) => ErrorKind::SnapshotUnavailable,
            (Some("sandbox_direct_failed" | "sandbox_unresponsive"), _, Some(true)) => ErrorKind::Busy { reason: BusyReason::Preparing },
            (Some("sandbox_direct_failed" | "sandbox_unresponsive"), ..) => ErrorKind::Server,
            (Some("machine_not_running" | "sandbox_not_ready"), ..) => ErrorKind::NotRunning,
            (Some("api_key_action_forbidden"), ..) => text(|field| field.action.as_deref()).map_or(ErrorKind::Forbidden, ErrorKind::ActionForbidden),
            (Some("api_key_sandbox_forbidden"), ..) => ErrorKind::SandboxForbidden,
            (Some("api_key_expired"), ..) => ErrorKind::KeyExpired,
            (Some("api_key_org_mismatch" | "api_key_org_forbidden"), ..) => ErrorKind::OrganizationForbidden,
            (other, ..) => match other.map(BusyReason::try_from) {
                Some(Ok(reason)) => ErrorKind::Busy { reason },
                Some(Err(strum::ParseError::VariantNotFound)) | None => status.into(),
            },
        };
        let next_start_at = read().find_map(|field| field.next_start_at);
        Self::Refused(Box::new(Refusal { kind, status, code: code.map(str::to_owned), message, request_id, retry_after, next_start_at, retryable, retry_error, body_error }))
    }

    #[must_use]
    pub const fn kind(&self) -> &ErrorKind {
        match self {
            Self::Refused(refusal) => &refusal.kind,
            Self::Failure(kind) | Self::Http { kind, .. } => kind,
            Self::Decode(_) => &ErrorKind::InvalidResponse,
            Self::File(_) => &ErrorKind::Transport,
            Self::UpgradeRefused(_) => &ErrorKind::Conflict,
        }
    }

    #[must_use]
    pub fn refusal(&self) -> Option<&Refusal> {
        match self {
            Self::Refused(refusal) => Some(refusal),
            Self::Failure(_) | Self::Http { .. } | Self::Decode(_) | Self::File(_) | Self::UpgradeRefused(_) => None,
        }
    }

    #[must_use]
    pub fn retry_after(&self) -> Option<Duration> { self.refusal()?.retry_after }

    #[must_use]
    pub fn start_retry_delay(&self, now: Timestamp, fallback: Duration) -> Option<Duration> {
        let refusal = self.refusal().filter(|refusal| matches!(refusal.kind, ErrorKind::RateLimited { .. }))?;
        let remaining = refusal.next_start_at.filter(|&at| at > now).map(|at| at.duration_since(now).unsigned_abs());
        Some(refusal.retry_after.max(remaining).unwrap_or(fallback))
    }

    #[must_use]
    pub fn is_transient(&self) -> bool {
        let retryable = self.refusal().and_then(|refusal| refusal.retryable);
        let kind = self.kind();
        !matches!(kind, ErrorKind::RateLimited { .. })
            && retryable.unwrap_or_else(|| [ErrorKind::Server, ErrorKind::RequestRateLimited].contains(kind) || matches!(self, Self::Http { kind: ErrorKind::Transport, .. }))
    }

    #[must_use]
    pub fn can_retry_access(&self) -> bool {
        let retryable = self.refusal().and_then(|refusal| refusal.retryable);
        let kind = self.kind();
        let waiting = [BusyReason::Preparing, BusyReason::Starting, BusyReason::Resuming].map(|reason| ErrorKind::Busy { reason });
        retryable.unwrap_or_else(|| self.is_transient() || *kind == ErrorKind::NotRunning || waiting.contains(kind))
    }

    pub(super) fn is_indeterminate(&self) -> bool { [ErrorKind::Server, ErrorKind::InvalidResponse].contains(self.kind()) || matches!(self, Self::Http { kind: ErrorKind::Transport, .. }) }

    #[must_use]
    pub fn retry_create<Key>(&self, key: Key, next_key: impl FnOnce() -> Key) -> Option<Key> {
        let refusal = self.refusal().map(|refusal| &refusal.kind);
        let replay = || {
            let pending = refusal == Some(&ErrorKind::Busy { reason: BusyReason::IdempotencyInProgress });
            (pending || self.is_transient() || matches!(self, Self::Decode(_))).then_some(key)
        };
        (refusal == Some(&ErrorKind::AtCapacity)).then(next_key).or_else(replay)
    }

    #[must_use]
    pub fn is_missing(&self) -> bool { self.refusal().is_some_and(|refusal| refusal.status == StatusCode::NOT_FOUND) }
}

impl From<&ProviderError> for &'static str {
    fn from(value: &ProviderError) -> Self { value.kind().into() }
}

impl From<reqwest::Error> for ProviderError {
    fn from(value: reqwest::Error) -> Self {
        let kind = match (value.status(), value.is_timeout(), value.is_decode(), value.is_builder()) {
            (Some(status), ..) => status.into(),
            (None, false, true, _) => ErrorKind::InvalidResponse,
            (None, false, _, true) => ErrorKind::InvalidRequest,
            _ => ErrorKind::Transport,
        };
        Self::Http { kind, source: value.without_url() }
    }
}
