// --- [MODULES] -------------------------------------------------------------------------

mod trailer;

use core::time::Duration;
use std::borrow::Cow;
use std::io::Write;
use std::process::{Command, Stdio};
use std::sync::LazyLock;

use itertools::Itertools as _;
use rasm_boat::SandboxClient;
use rasm_ssh::{Multiplexing, Target};
use reqwest::blocking::Body;
use serde_json::json;
use tempfile::NamedTempFile;
use xxhash_rust::xxh3::xxh3_64;

use crate::config::{Config, Step};
use crate::errors::{AppError, Failure};
use crate::provider::upload_timeout;
use crate::transport::{self, TransferError, shell_quote, text};

// --- [VALUES] --------------------------------------------------------------------------

const SCRIPT: &str = include_str!("runner/sandbox.sh");

pub(crate) const EXIT_MISSING: i32 = 96;
pub(crate) const MEMBER_ENV: &str = "NAVGAN_MEMBER";
pub(crate) const REMOTE_HOME: &str = "/home/user";
pub(crate) const REMOTE_STATE_DIR: &str = "/home/user/.navgan";

static SCRIPT_PATH: LazyLock<String> = LazyLock::new(|| format!("{REMOTE_STATE_DIR}/bin/runner-{}.sh", content_hash(SCRIPT.as_bytes())));

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Spec {
    text: String,
    pub(crate) hash: String,
}

impl Spec {
    #[must_use]
    pub(crate) fn new(config: &Config) -> Option<Self> { Self::with_env(config, []) }

    pub(crate) fn with_env(config: &Config, variables: impl IntoIterator<Item = (String, String)>) -> Option<Self> {
        let Config { run, setup, ensure, service, .. } = config;
        let variables = variables.into_iter().collect::<Vec<_>>();
        (!setup.is_empty() || !ensure.is_empty() || !service.is_empty() || !run.env.is_empty() || !variables.is_empty()).then(|| {
            let fingerprint = step_fingerprint(config);
            let [setup, ensure] = [setup, ensure].map(|steps| steps.iter().map(|step| (fingerprint(step), step)).collect_vec());
            let text = json!({
                "environment": run.env,
                "variables": variables,
                "setup": setup,
                "ensure": ensure,
                "services": service,
            })
            .to_string();
            let hash = content_hash(text.as_bytes());
            Self { text, hash }
        })
    }
}

pub(crate) struct Host<'host> {
    pub target: &'host Target,
    pub sandbox: Option<SandboxClient>,
    pub spec: Option<&'host Spec>,
    pub checkout: &'host str,
    pub member: &'host str,
}

impl Host<'_> {
    pub(crate) fn command(&self, args: &[String], tunnel: Option<Command>) -> Command {
        let mut command = tunnel.unwrap_or_else(|| self.target.command(Multiplexing::Shared, ["-q", "-T"]));
        command.arg(remote_invocation(self.checkout, self.member, args));
        command
    }

    pub(crate) fn install(&self) -> Result<(), AppError> {
        let path = SCRIPT_PATH.as_str();
        let (script, input) = match self.spec {
            None => (format!("cat >{path}.$$"), Cow::Borrowed(SCRIPT.as_bytes())),
            Some(spec) => {
                let directory = format!("{REMOTE_STATE_DIR}/specs");
                let definition = format!("{directory}/{}.json", spec.hash);
                let split = format!("mkdir -p {directory} && head -c {} >{path}.$$ && cat >{definition}.$$ && mv {definition}.$$ {definition}", SCRIPT.len());
                (split, Cow::Owned([SCRIPT.as_bytes(), spec.text.as_bytes()].concat()))
            }
        };
        let script = format!("mkdir -p {REMOTE_STATE_DIR}/bin && {script} && mv {path}.$$ {path}");
        let step = format!("uploading {path} to {}", self.target.alias());
        let sent = transport::run(self.target, &script, Stdio::piped(), &input, &step, Duration::from_mins(2)).map_err(|error| self.explain_timeout(error.into()))?;
        Ok(sent.status.success().ok_or_else(|| TransferError::Ssh { step, status: sent.status, stderr: text(&sent.stderr) })?)
    }

    pub(crate) fn explain_timeout(&self, error: AppError) -> AppError {
        let observed = self
            .sandbox
            .as_ref()
            .filter(|_| matches!(error.cause.as_ref(), Failure::Transfer(TransferError::StepTimeout { .. })))
            .map(|handle| handle.client.require(&handle.id).map(|sandbox| (sandbox.is_degraded(), sandbox)));
        match observed {
            None => error,
            Some(Ok((true, sandbox))) => TransferError::DegradedTimeout { timeout: error, condition: sandbox.condition().to_string() }.into(),
            Some(Ok((false, sandbox))) => error.with_hint(sandbox.condition()),
            Some(Err(unread)) => error.with_hint(format_args!("provider state unavailable: {unread}")),
        }
    }

    pub(crate) fn upload(&self, name: &str, file: &NamedTempFile, bytes: u64) -> Option<Result<(), AppError>> {
        signed(self.sandbox.as_ref(), bytes).map(|sandbox| {
            let source = file.reopen().map_err(TransferError::io("opening the pack"))?;
            sandbox.upload(&format!("{REMOTE_STATE_DIR}/in/{name}"), Body::sized(source, bytes), upload_timeout(bytes)).map_err(AppError::from)
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn signed_download(sandbox: Option<&SandboxClient>, path: &str, output: &mut dyn Write, expected: u64) -> Option<Result<(), AppError>> {
    signed(sandbox, expected).map(|sandbox| {
        let received = sandbox.download(path, output)?;
        Ok((received == expected).ok_or(TransferError::Incomplete { received, expected })?)
    })
}

#[must_use]
pub(crate) fn content_hash(bytes: &[u8]) -> String { format!("{:016x}", xxh3_64(bytes)) }

pub(super) fn step_fingerprint(config: &Config) -> impl Fn(&Step) -> String + use<> {
    let environment = content_hash(json!([config.run.env, config.run.github_token]).to_string().as_bytes());
    move |step| content_hash(json!([environment, step]).to_string().as_bytes())
}

fn signed(sandbox: Option<&SandboxClient>, bytes: u64) -> Option<&SandboxClient> {
    sandbox.filter(|_| {
        let minimum = std::env::var_os("NAVGAN_SIGNED_URL_MIN_BYTES").as_deref().and_then(std::ffi::OsStr::to_str).map(|value| value.trim().parse());
        bytes
            > match minimum {
                Some(Ok(threshold)) => threshold,
                Some(Err(core::num::ParseIntError { .. })) | None => 512 * 1024,
            }
    })
}

pub(crate) fn remote_invocation(checkout: &str, member: &str, args: &[String]) -> String {
    let checkout = shell_quote(checkout);
    let member = shell_quote(member);
    let arguments = args.iter().map(|arg| shell_quote(arg)).format(" ");
    format!("[ -f {path} ] || exit {EXIT_MISSING}; {MEMBER_ENV}={member} exec bash {path} {checkout} {arguments}", path = *SCRIPT_PATH)
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use trailer::{Finished, Piece, Resources, Trailer, TrailerFilter};
