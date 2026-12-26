// --- [MODULES] -------------------------------------------------------------------------

mod trailer;

use core::time::Duration;
use std::borrow::Cow;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::{Arc, LazyLock};

use itertools::Itertools as _;
use rasm_boat::Provider;
use rasm_ssh::forward::Forward;
use rasm_ssh::{Multiplexing, Target};
use serde_json::json;
use xxhash_rust::xxh3::xxh3_64;

use crate::config::Config;
use crate::errors::{AppError, Failure};
use crate::project::Definition;
use crate::provider::upload_timeout;
use crate::transport::{self, TransferError, shell_quote, text};

// --- [VALUES] --------------------------------------------------------------------------

const SCRIPT: &str = include_str!("runner/sandbox.sh");

pub(crate) const EXIT_MISSING: i32 = 96;
pub(crate) const MEMBER_ENV: &str = "BOATPARTY_MEMBER";
pub(crate) const REMOTE_HOME: &str = "/home/user";
pub(crate) const REMOTE_STATE_DIR: &str = "/home/user/.boatparty";

static SCRIPT_PATH: LazyLock<String> = LazyLock::new(|| format!("{REMOTE_STATE_DIR}/bin/runner-{}.sh", content_hash(SCRIPT.as_bytes())));

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Spec {
    text: Arc<str>,
    pub(crate) hash: Arc<str>,
    pub(crate) checkout: Arc<str>,
}

impl Spec {
    #[must_use]
    pub(crate) fn new(project: &Definition) -> Self { Self::with_env(project, []) }

    pub(crate) fn with_env(project: &Definition, variables: impl IntoIterator<Item = (String, String)>) -> Self {
        let Config { run, setup, ensure, service, .. } = &project.config;
        let variables = variables.into_iter().collect::<Vec<_>>();
        let environment = variables.iter().map(|(name, value)| (name, value)).chain(&run.env).collect::<Vec<_>>();
        let text = json!({
            "environment": environment,
            "setup": setup,
            "ensure": ensure,
            "services": service,
        })
        .to_string();
        let hash = content_hash(text.as_bytes()).into();
        Self { text: text.into(), hash, checkout: Arc::from(project.checkout.as_str()) }
    }
}

#[derive(Debug, thiserror::Error, strum::IntoStaticStr)]
pub(crate) enum RouteError {
    #[error("the sandbox takes no signed transfer")]
    #[strum(serialize = "sync_failed")]
    Unsigned,
    #[error("{timeout}; {condition}")]
    #[strum(serialize = "degraded_timeout")]
    Degraded { timeout: AppError, condition: String },
}

pub(crate) struct Host {
    pub target: Target,
    pub upload: Option<SignedUpload>,
    pub spec: Option<Spec>,
    pub dedicated: Option<Vec<Forward>>,
    pub member: Option<String>,
}

pub(crate) struct SignedUpload {
    pub provider: Provider,
    pub sandbox_id: String,
}

impl Host {
    pub(crate) fn command(&self, args: &[String]) -> Command {
        let dedicated = self.dedicated.as_deref().filter(|_| args.first().is_some_and(|mode| mode == "serve"));
        let mut command = dedicated.map_or_else(|| self.target.command(Multiplexing::Shared, ["-q", "-T"]), |forwards| self.target.tunnel(forwards));
        command.arg(remote_invocation(self.spec.as_ref().map(|spec| spec.checkout.as_ref()), self.member.as_deref(), args));
        command
    }

    pub(crate) fn install(&self) -> Result<(), AppError> {
        let path = SCRIPT_PATH.as_str();
        let (script, input) = match self.spec.as_ref() {
            None => (format!("cat >{path}.$$"), Cow::Borrowed(SCRIPT.as_bytes())),
            Some(spec) => {
                let definition = format!("{REMOTE_STATE_DIR}/specs/{}.json", spec.hash);
                let split = format!("head -c {} >{path}.$$ && cat >{definition}.$$ && mv {definition}.$$ {definition}", SCRIPT.len());
                (split, Cow::Owned([SCRIPT.as_bytes(), spec.text.as_bytes()].concat()))
            }
        };
        let script = format!("mkdir -p {REMOTE_STATE_DIR}/bin {REMOTE_STATE_DIR}/specs && {script} && mv {path}.$$ {path}");
        let step = format!("uploading {path} to {}", self.target.alias());
        let sent = transport::run(&self.target, &script, Stdio::piped(), &input, &step, Duration::from_mins(2)).map_err(|error| self.explain_timeout(error.into()))?;
        Ok(sent.status.success().ok_or_else(|| TransferError::Ssh { step, status: sent.status, stderr: text(&sent.stderr) })?)
    }

    pub(crate) fn explain_timeout(&self, error: AppError) -> AppError {
        match self.upload.as_ref().filter(|_| matches!(error.cause.as_ref(), Failure::Transfer(TransferError::StepTimeout { .. }))).map(|upload| upload.provider.get(&upload.sandbox_id)) {
            None => error,
            Some(Ok(sandbox)) if sandbox.is_degraded() => RouteError::Degraded { timeout: error, condition: sandbox.condition().to_string() }.into(),
            Some(Ok(sandbox)) => error.with_hint(sandbox.condition()),
            Some(Err(unread)) => error.with_hint(format_args!("provider state unavailable: {unread}")),
        }
    }

    pub(crate) fn spec_hash(&self) -> Option<String> { self.spec.as_ref().map(|spec| spec.hash.as_ref().to_owned()) }

    pub(crate) fn upload_threshold(&self) -> Option<u64> { self.upload.as_ref().map(|_| upload_threshold()) }

    pub(crate) fn upload(&self, name: &str, file: &Path) -> Result<(), AppError> {
        let SignedUpload { provider, sandbox_id } = self.upload.as_ref().ok_or(RouteError::Unsigned)?;
        Ok(provider.upload_file(sandbox_id, &format!("{REMOTE_STATE_DIR}/in/{name}"), file, upload_timeout)?)
    }

    pub(crate) fn download(&self, name: &str, file: &Path) -> Result<(), AppError> {
        let SignedUpload { provider, sandbox_id } = self.upload.as_ref().ok_or(RouteError::Unsigned)?;
        Ok(provider.download_file(sandbox_id, &format!("{REMOTE_STATE_DIR}/out/{name}"), file)?)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub(crate) fn content_hash(bytes: &[u8]) -> String { format!("{:016x}", xxh3_64(bytes)) }

pub(crate) fn upload_threshold() -> u64 {
    match std::env::var_os("BOATPARTY_SIGNED_URL_MIN_BYTES").as_deref().and_then(std::ffi::OsStr::to_str).map(|value| value.trim().parse()) {
        Some(Ok(bytes)) => bytes,
        Some(Err(core::num::ParseIntError { .. })) | None => 512 * 1024,
    }
}

pub(crate) fn remote_invocation(checkout: Option<&str>, member: Option<&str>, args: &[String]) -> String {
    let environment = [("BOATPARTY_RUNNER_REPO", checkout), (MEMBER_ENV, member)]
        .into_iter()
        .filter_map(|(name, value)| Some((name, shell_quote(value?))))
        .format_with("", |(name, value), out| out(&format_args!("{name}={value} ")));
    format!("[ -f {path} ] || exit {EXIT_MISSING}; {environment}exec bash {path} {}", args.iter().map(|arg| shell_quote(arg)).format(" "), path = *SCRIPT_PATH)
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use trailer::{Finished, Piece, Resources, Trailer, TrailerFilter};
