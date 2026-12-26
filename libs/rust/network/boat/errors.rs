use core::num::ParseFloatError;
use core::time::{Duration, TryFromFloatSecsError};
use core::{fmt, iter};
use std::io;

use jiff::Timestamp;
use reqwest::StatusCode;
use reqwest::blocking::Response;
use reqwest::header::{RETRY_AFTER, ToStrError};
use serde::Deserialize;

use crate::provider::StartWindow;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, strum::EnumString)]
#[strum(serialize_all = "snake_case")]
pub enum BusyReason {
    #[strum(serialize = "sandbox_restoring", serialize = "sandbox_securing", serialize = "ssh_host_key_unavailable")]
    Preparing,
    #[strum(serialize = "sandbox_starting", serialize = "desktop_not_ready")]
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
    RateLimited { window: Option<StartWindow>, next_start_at: Option<Timestamp> },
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
            StatusCode::BAD_REQUEST => Self::InvalidRequest,
            StatusCode::UNAUTHORIZED => Self::Unauthorized,
            StatusCode::FORBIDDEN => Self::Forbidden,
            StatusCode::NOT_FOUND => Self::NotFound,
            server if server.is_server_error() => Self::Server,
            _ => Self::Unknown,
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ProviderError {
    #[error(transparent)]
    Invalid(#[from] ErrorKind),
    #[error("{kind}")]
    Http { kind: ErrorKind, source: reqwest::Error },
    #[error("{}", ErrorKind::Transport)]
    File(#[from] io::Error),
    #[error("the provider failed to upgrade the sandbox")]
    UpgradeRefused,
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
    pub retry_error: Option<RetryError>,
    #[source]
    pub body_error: Option<reqwest::Error>,
}

impl fmt::Display for Refusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.kind)?;
        self.message.as_deref().filter(|&message| Some(message) != self.code.as_deref()).map_or(Ok(()), |message| write!(f, ": {message}"))?;
        self.code.as_ref().map_or(Ok(()), |code| write!(f, " ({code})"))?;
        self.retry_after.map_or(Ok(()), |delay| write!(f, "; retry after {}s", delay.as_secs()))?;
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
        let header = response.headers().get(RETRY_AFTER).cloned();
        let (body, body_error) = match response.json::<Fields>() {
            Ok(body) => (Some(body), None),
            Err(error) => (None, Some(error.without_url())),
        };
        let fields = || {
            iter::successors(body.as_ref(), |field| match &field.error {
                Some(Detail::Fields(inner)) => Some(inner.as_ref()),
                Some(Detail::Code(_)) | None => field.details.as_deref(),
            })
        };
        let code = fields()
            .filter_map(|field| field.code.as_deref())
            .chain(fields().filter_map(|field| match &field.error {
                Some(Detail::Code(code)) => Some(code.as_str()),
                Some(Detail::Fields(_)) | None => None,
            }))
            .find(|code| !code.is_empty());
        let message = fields().find_map(|field| field.message.clone());
        let request_id = fields().find_map(|field| field.request_id.clone());
        let delay = || -> Result<_, RetryError> {
            let seconds = match fields().find_map(|field| field.retry_after_seconds).or_else(|| fields().find_map(|field| field.retry_after)) {
                Some(value) => Some(value),
                None => header.as_ref().map(|value| Ok::<_, RetryError>(value.to_str()?.parse()?)).transpose()?,
            };
            Ok(seconds.map(Duration::try_from_secs_f64).transpose()?)
        };
        let (retry_after, retry_error) = match delay() {
            Ok(duration) => (duration, None),
            Err(error) => (None, Some(error)),
        };
        let kind = match code {
            Some(code) if let Ok(reason) = BusyReason::try_from(code) => ErrorKind::Busy { reason },
            Some("rate_limited") => ErrorKind::RateLimited { window: fields().find_map(|field| field.window), next_start_at: fields().find_map(|field| field.next_start_at) },
            Some("IP_RATE_LIMIT_EXCEEDED") => ErrorKind::RequestRateLimited,
            Some("limit_reached") => ErrorKind::ConcurrencyLimit,
            Some("member_limit_reached") => ErrorKind::MemberLimit,
            Some("trial_compute_limit_reached") => ErrorKind::TrialLimit,
            Some("billing_required" | "credit_required") => ErrorKind::Billing,
            Some("team_member_cap_reached") => ErrorKind::MemberCap,
            Some("no_ready_machine" | "out_of_capacity" | "service_unavailable") => ErrorKind::AtCapacity,
            Some("legacy_snapshot" | "snapshot_not_indexed" | "base_image_file" | "inventory_too_large" | "is_symlink") => ErrorKind::NotFound,
            Some("sandbox_direct_failed") if fields().find_map(|field| field.retryable) == Some(true) || fields().any(|field| field.message.as_deref() == Some("sandbox_restoring")) =>
                ErrorKind::Busy { reason: BusyReason::Preparing },
            Some("sandbox_direct_failed") => ErrorKind::Server,
            Some("machine_not_running" | "sandbox_not_ready" | "sandbox_unresponsive") => ErrorKind::NotRunning,
            Some("api_key_action_forbidden") => fields().find_map(|field| field.action.clone()).map_or(ErrorKind::Forbidden, ErrorKind::ActionForbidden),
            Some("api_key_sandbox_forbidden") => ErrorKind::SandboxForbidden,
            Some("api_key_expired") => ErrorKind::KeyExpired,
            Some("api_key_org_mismatch" | "api_key_org_forbidden") => ErrorKind::OrganizationForbidden,
            Some("account_not_ready" | "resume_failed" | "snapshots_disabled" | "idempotency_key_reused") => ErrorKind::Conflict,
            Some("type_too_small") => ErrorKind::InvalidRequest,
            _ => status.into(),
        };
        Self::Refused(Box::new(Refusal { kind, status, code: code.map(str::to_owned), message, request_id, retry_after, retry_error, body_error }))
    }

    #[must_use]
    pub const fn kind(&self) -> &ErrorKind {
        match self {
            Self::Refused(refusal) => &refusal.kind,
            Self::Invalid(kind) | Self::Http { kind, .. } => kind,
            Self::File(_) => &ErrorKind::Transport,
            Self::UpgradeRefused => &ErrorKind::Conflict,
        }
    }

    #[must_use]
    pub fn refusal(&self) -> Option<&Refusal> {
        match self {
            Self::Refused(refusal) => Some(refusal),
            Self::Invalid(_) | Self::Http { .. } | Self::File(_) | Self::UpgradeRefused => None,
        }
    }

    #[must_use]
    pub fn retry_after(&self) -> Option<Duration> { self.refusal()?.retry_after }
}

impl From<&ProviderError> for &'static str {
    fn from(value: &ProviderError) -> Self { value.kind().into() }
}

impl From<reqwest::Error> for ProviderError {
    fn from(value: reqwest::Error) -> Self {
        let kind = match value.status() {
            Some(status) => status.into(),
            None if value.is_decode() => ErrorKind::InvalidResponse,
            None if value.is_builder() => ErrorKind::InvalidRequest,
            None => ErrorKind::Transport,
        };
        Self::Http { kind, source: value.without_url() }
    }
}
