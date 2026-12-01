#![feature(default_field_values, error_reporter)]
#![cfg_attr(windows, feature(windows_by_handle))]

use core::iter;
use core::time::Duration;
use std::collections::BTreeMap;
use std::error::Report;
use std::ffi::{OsStr, OsString};
use std::path::{self, PathBuf};
use std::process::{ExitCode, Stdio};
use std::{env, io};

use backon::ExponentialBuilder;
use camino::Utf8PathBuf;
use clap::{Parser, ValueEnum, ValueHint};
use itertools::Itertools as _;
use jiff::Timestamp;
use jiff::fmt::friendly::SpanParser;
use nonempty_collections::NEVec;
use opentelemetry::global;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_cli::{CommandError, Folder, Invocation, Root};
use rasm_ipc::{Endpoint, Hello, IpcError, Limits, Opened};
use rasm_mcp::{Ended, Phase, Resumable};
use rasm_telemetry::Environment;
use rasm_telemetry::process::{Options, Program};
use rmcp::ErrorData;
use rmcp::transport::async_rw::DEFAULT_MAX_LINE_LENGTH;
use serde::{Deserialize, Serialize};
use tokio::io::AsyncWriteExt as _;
use tokio::runtime::Builder;
use tracing_subscriber::layer::Identity;

// --- [TYPES] ---------------------------------------------------------------------------

type Build = (i64, i32, u64);

type FileId = cfg_select! {
    unix => { (u64, u64) }
    windows => { (Option<u32>, Option<u64>) }
};

type ServerKey = (Command, Option<u64>);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, ValueEnum, Serialize, Deserialize)]
enum Per {
    #[value(help = "Each session runs its own server, for a server holding per-session state")]
    Session,
    #[default]
    #[value(help = "Sessions with the same working directory share one server")]
    Directory,
    #[value(help = "Every session of the user shares one server, which runs in the home folder")]
    User,
}

#[derive(Debug, Clone, Copy, derive_more::Display)]
enum Operation {
    #[display("read this executable")]
    Executable,
    #[display("read the server command file")]
    Inspect,
    #[display("resolve the server directory")]
    Directory,
    #[display("relay messages")]
    Relay,
    #[display("write the state report")]
    Report,
    #[display("watch the temporary folders for the sockets servers bind")]
    Watch,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROTOCOL: u32 = 3;
const OPENING: Limits = Limits { line: 4 << 20, deadline: Duration::from_secs(10) };
const BUFFER: usize = 256 << 10;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(version, about = "Shares one stdio MCP server process across every agent session that configures the same server", long_about = None)]
#[command(override_usage = "mcp-muxer [OPTIONS] -- <COMMAND> [ARGUMENTS]...\n       mcp-muxer [OPTIONS]")]
#[command(after_help = "With a COMMAND, serves that stdio MCP server to this session through the shared daemon. With none, prints the daemon state as JSON.\n\
A session whose server cannot be found or reached gets the cause as the error of each request it sends.\n\
Environment: a server starts with the variables a login of the user's account yields, under each --env value, and with no other variable of a session.\n\
An interactive login shell run in the server's directory yields them on Unix, and the environment of a new logon on Windows.\n\
The daemon resolves the program against the PATH of that environment in the server's directory, and replaces a server once its program resolves to another file and no call is in flight.\n\
The daemon exports telemetry under the OTEL_ variables of the session that started it.\n\
Requests to a server opened with initialize carry their session's client capabilities and identity in _meta.\n\
Calls of a method and target not yet seen to finish without asking run one at a time, so a server request reaches the calling session or is refused when that session lacks its capability.")]
struct Cli {
    #[arg(long, value_enum, default_value_t, help = "Sessions that share one server process")]
    per: Per,
    #[arg(long, value_name = "NAME[=VALUE]")]
    #[arg(help = "Variable the server receives, a literal or this session's value; sessions with differing values never share a server")]
    env: Vec<String>,
    #[arg(long, value_name = "DIRECTORY", value_hint = ValueHint::DirPath, help = "Directory the server runs in, default this session's working directory")]
    directory: Option<PathBuf>,
    #[arg(long, value_name = "DURATION", value_parser = |text: &str| SpanParser::new().parse_unsigned_duration(text))]
    #[arg(help = "Time a server has to exit once its input closes, then again after TERM before KILL, default 500ms")]
    grace: Option<Duration>,
    #[arg(long, env = rasm_cli::DERIVED, value_name = "DURATION", help_heading = "Daemon", value_parser = |text: &str| SpanParser::new().parse_unsigned_duration(text))]
    #[arg(help = "Time a server stays up after its last session left, default 300 times its start cost between 1m and 2h")]
    idle: Option<Duration>,
    #[arg(long, hide = true, value_name = "INSTANCE")]
    daemon: Option<String>,
    #[arg(last = true, value_name = "COMMAND", value_hint = ValueHint::CommandWithArguments, help = "Stdio MCP server program and its arguments")]
    command: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
struct Command {
    program: PathBuf,
    arguments: Vec<String>,
    directory: PathBuf,
    environment: BTreeMap<String, String>,
    grace: Option<Duration>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Binary {
    path: PathBuf,
    id: FileId,
    modified: Timestamp,
}

#[derive(Debug, Serialize, Deserialize)]
struct Launch {
    command: Command,
    per: Per,
}

#[derive(Debug, Serialize, Deserialize)]
enum Request {
    Serve(Box<Launch>),
    Report,
}

#[derive(Debug, Serialize, Deserialize)]
enum Welcome {
    Serving,
    State(Box<State>),
}

#[derive(Debug, Serialize, Deserialize)]
struct State {
    pid: u32,
    build: Build,
    started: Timestamp,
    memory: Option<u64>,
    sessions: usize,
    calls: usize,
    servers: Vec<ServerState>,
}

#[derive(Debug, Serialize, Deserialize)]
struct ServerState {
    program: PathBuf,
    arguments: Vec<String>,
    directory: PathBuf,
    binary: Option<Binary>,
    phase: Phase,
    lifecycle: Option<rasm_mcp::Lifecycle>,
    sessions: usize,
    calls: usize,
    starts: u32,
    failures: usize,
    cause: Option<NEVec<rasm_mcp::Cause>>,
    start_cost: Option<Duration>,
    pid: Option<u32>,
    memory: Option<u64>,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum MuxerError {
    #[error("cannot {operation}")]
    Io { operation: Operation, source: io::Error },
    #[error("cannot find {} on PATH", program.display())]
    Missing { program: PathBuf, source: which::Error },
    #[error(transparent)]
    Entry(#[from] CommandError),
    #[error(transparent)]
    Ipc(#[from] IpcError),
    #[error("cannot encode a message")]
    Encode(#[source] serde_json::Error),
    #[error("environment variable {} is not Unicode", name.display())]
    Environment { name: OsString },
    #[error("--env {text} names no NAME")]
    Variable { text: String },
    #[error("daemon closed the session before any answer")]
    Unanswered,
}

impl From<MuxerError> for sysexits::ExitCode {
    fn from(value: MuxerError) -> Self {
        match value {
            MuxerError::Io { operation: _, source } => source.into(),
            MuxerError::Entry(error) => error.into(),
            MuxerError::Missing { program: _, source: _ } | MuxerError::Ipc(_) | MuxerError::Unanswered => Self::Unavailable,
            MuxerError::Encode(_) => Self::Software,
            MuxerError::Environment { name: _ } => Self::DataErr,
            MuxerError::Variable { text: _ } => Self::Usage,
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn digest(value: &impl Serialize) -> serde_json::Result<String> { Ok(format!("{:016x}", xxhash_rust::xxh3::xxh3_64(&serde_json::to_vec(value)?))) }

async fn run(invocation: Invocation<Cli>) -> Result<ExitCode, MuxerError> {
    const REACH: ExponentialBuilder =
        ExponentialBuilder::new().with_min_delay(Duration::from_millis(2)).with_max_delay(Duration::from_millis(250)).without_max_times().with_total_delay(Some(Duration::from_secs(12)));
    const UNANSWERED: u8 = 3;
    #[derive(Serialize)]
    struct Printed<'held> {
        daemon: Option<State>,
        runtime: &'held Utf8PathBuf,
        cache: &'held Utf8PathBuf,
    }
    let failed = |operation: Operation| move |source: io::Error| MuxerError::Io { operation, source };
    let Invocation { args: Cli { per, env: assignments, directory, grace, idle, daemon: serving, command: argv }, executable, styles: _, folders, filter: _, parent, settings, export } = invocation;
    let folder = |folder: Folder| folders[folder].as_ref().ok_or(CommandError::Folder { folder });
    let (runtime, cache) = (folder(Folder::Runtime)?, folder(Folder::Cache)?);
    let instance = match &serving {
        Some(instance) => instance.clone(),
        None => format!("{}-{}", env!("CARGO_PKG_NAME"), digest(&settings).map_err(MuxerError::Encode)?),
    };
    let endpoint = Endpoint::new(runtime.as_std_path(), &instance, Some(BUFFER));
    let built = fs_err::tokio::metadata(&executable)
        .await
        .and_then(|file| {
            let modified = Timestamp::try_from(file.modified()?).map_err(io::Error::other)?;
            Ok((modified.as_second(), modified.subsec_nanosecond(), file.len()))
        })
        .map_err(failed(Operation::Executable))?;
    let hello = |body: Request| Hello { protocol: PROTOCOL, build: built, body };
    if serving.is_some() {
        return daemon::serve(endpoint?, cache, idle, built).await.map(|()| ExitCode::SUCCESS);
    }
    let Some(argv) = NEVec::try_from_vec(argv) else {
        let daemon = match rasm_ipc::attach::<_, _, Welcome>(&endpoint?, &hello(Request::Report), OPENING).await? {
            Some(Opened { body: Welcome::State(state), reader: _, writer: _ }) => Some(*state),
            Some(Opened { body: Welcome::Serving, reader: _, writer: _ }) | None => None,
        };
        let mut printed = serde_json::to_vec_pretty(&Printed { daemon, runtime, cache }).map_err(MuxerError::Encode)?;
        printed.push(b'\n');
        tokio::io::stdout().write_all(&printed).await.map_err(failed(Operation::Report))?;
        return Ok(ExitCode::SUCCESS);
    };
    let (input, output) = cfg_select! {
        unix => rasm_process::standard(Some(BUFFER)).map_err(failed(Operation::Relay))?,
        _ => (tokio::io::stdin(), tokio::io::stdout()),
    };
    let mut session = Resumable::new(input, output, DEFAULT_MAX_LINE_LENGTH);
    let served = async {
        let held = BTreeMap::from_iter(env::vars_os());
        let parsed = assignments.into_iter().map(|text| match (text.split_once('='), held.get(OsStr::new(&text)).map(|value| value.to_str())) {
            (Some(("", _)), _) => Err(MuxerError::Variable { text }),
            (Some((name, value)), _) => Ok(Some((name.to_owned(), value.to_owned()))),
            (None, _) if text.is_empty() => Err(MuxerError::Variable { text }),
            (None, Some(Some(value))) => Ok(Some((text, value.to_owned()))),
            (None, Some(None)) => Err(MuxerError::Environment { name: text.into() }),
            (None, None) => Ok(None),
        });
        let declared = parsed.flatten_ok().collect::<Result<BTreeMap<_, _>, _>>()?;
        let (program, arguments) = argv.split_first();
        let directory = match (per, directory) {
            (Per::User, None) => dirs::home_dir().ok_or_else(|| io::Error::from(io::ErrorKind::NotFound)),
            (Per::Session | Per::Directory | Per::User, stated) => path::absolute(stated.unwrap_or_else(|| PathBuf::from("."))),
        }
        .map_err(failed(Operation::Directory))?;
        let request = hello(Request::Serve(Box::new(Launch { command: Command { program: program.into(), arguments: arguments.to_vec(), directory, environment: declared, grace }, per })));
        let start = || {
            let located = folders
                .iter()
                .filter_map(|(kind, path)| match kind {
                    Folder::Output(_) => None,
                    Folder::Cache | Folder::State | Folder::Runtime => Some([format!("--{}-dir", Root::from(kind)), path.as_ref()?.to_string()]),
                })
                .flatten();
            let mut daemon = tokio::process::Command::new(&executable);
            daemon.args(["--daemon", &instance]).args(located).env_clear().envs(held.iter().filter(|(name, _)| name.to_str().is_some_and(Options::exported)));
            daemon.envs(iter::chain(&settings, &export).map(|(name, value)| (name, value)));
            daemon.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
            #[cfg(target_vendor = "apple")]
            daemon.env("MallocSpaceEfficient", "1");
            global::get_text_map_propagator(|propagator| propagator.inject_context(&parent, &mut Environment(daemon.as_std_mut())));
            rasm_process::detached(daemon).spawn().map(drop)
        };
        let endpoint = endpoint?;
        let mut spare = 0..UNANSWERED;
        loop {
            let Opened { body: Welcome::Serving | Welcome::State(_), reader, writer } = rasm_ipc::connect::<_, _, _, Welcome>(&endpoint, &request, OPENING, REACH, &start).await?;
            match session.over(reader, writer).await.map_err(failed(Operation::Relay))? {
                Ended::Client => break Ok(ExitCode::SUCCESS),
                Ended::Link { delivered: true } => spare = 0..UNANSWERED,
                Ended::Link { delivered: false } if spare.next().is_none() => break Err(MuxerError::Unanswered),
                Ended::Link { delivered: false } => {}
            }
        }
    }
    .await;
    if let Err(error) = &served
        && let Err(unsent) = session.refuse(&ErrorData::internal_error(Report::new(error).to_string(), None)).await
    {
        tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&unsent), "cause not delivered to the client");
    }
    served
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod daemon;

fn main() -> ExitCode {
    rasm_cli::run(
        Program { scopes: Vec::from_iter([env!("CARGO_CRATE_NAME"), "rasm_ipc", "rasm_mcp", "rasm_process"].map(|scope| (scope, None))), .. },
        io::stderr,
        Identity::new(),
        |cli: &Cli| if cli.daemon.is_some() { Builder::new_multi_thread() } else { Builder::new_current_thread() },
        async |invocation| run(invocation).await.map_err(NEVec::new),
    )
}
