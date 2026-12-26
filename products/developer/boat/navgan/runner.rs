// --- [MODULES] -------------------------------------------------------------------------

mod trailer;

use core::time::Duration;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::{Arc, LazyLock};

use itertools::Itertools as _;
use rasm_boat::Provider;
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
        Self { hash: content_hash(text.as_bytes()).into(), text: text.into(), checkout: Arc::from(project.checkout.as_str()) }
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
    pub dedicated: Option<Vec<String>>,
    pub member: Option<String>,
}

pub(crate) struct SignedUpload {
    pub provider: Provider,
    pub sandbox_id: String,
}

impl Host {
    fn write(&self, path: &str, content: &str) -> Result<(), AppError> {
        let quoted = shell_quote(path);
        let step = format!("uploading {path} to {}", self.target.alias());
        let folder = Path::new(path).parent().and_then(Path::to_str).unwrap_or(".");
        let script = format!("mkdir -p {} && cat >{quoted}.$$ && mv {quoted}.$$ {quoted}", shell_quote(folder));
        let sent = transport::run(&self.target, &script, Stdio::piped(), content.as_bytes(), &step, Duration::from_mins(2)).map_err(|error| self.explain_timeout(error.into()))?;
        Ok(sent.status.success().ok_or_else(|| TransferError::Ssh { step, status: sent.status, stderr: text(&sent.stderr) })?)
    }

    pub(crate) fn command(&self, args: &[String]) -> Command {
        let dedicated = self.dedicated.as_deref().filter(|_| args.first().is_some_and(|mode| mode == "serve"));
        let mut command = dedicated
            .map_or_else(|| self.target.command(Multiplexing::Shared, ["-q", "-T"]), |forwards| self.target.command(Multiplexing::Dedicated, forwards.iter().map(String::as_str).chain(["-T"])));
        command.arg(remote_invocation(self.spec.as_ref().map(|spec| spec.checkout.as_ref()), self.member.as_deref(), args));
        command
    }

    pub(crate) fn install(&self) -> Result<(), AppError> {
        self.write(&SCRIPT_PATH, SCRIPT)?;
        self.spec.as_ref().map_or(Ok(()), |spec| self.write(&format!("{REMOTE_STATE_DIR}/specs/{}.json", spec.hash), &spec.text))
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

pub(crate) fn upload_threshold() -> u64 { std::env::var("BOATPARTY_SIGNED_URL_MIN_BYTES").ok().and_then(|value| value.trim().parse().ok()).unwrap_or(512 * 1024) }

pub(crate) fn remote_invocation(checkout: Option<&str>, member: Option<&str>, args: &[String]) -> String {
    let environment = [("BOATPARTY_RUNNER_REPO", checkout), (MEMBER_ENV, member)].into_iter().filter_map(|(name, value)| Some(format!("{name}={} ", shell_quote(value?))));
    format!("[ -f {path} ] || exit {EXIT_MISSING}; {}exec bash {path} {}", environment.format(""), args.iter().map(|arg| shell_quote(arg)).format(" "), path = *SCRIPT_PATH)
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use trailer::{Finished, Piece, Resources, Trailer, TrailerFilter};
