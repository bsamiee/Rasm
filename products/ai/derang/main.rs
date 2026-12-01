#![feature(default_field_values, error_reporter, lock_value_accessors, nonpoison_mutex, sync_nonpoison)]

use core::net::SocketAddr;
use core::time::Duration;
use std::error::Report;
use std::io;
use std::process::ExitCode;

use camino::Utf8PathBuf;
use clap::Parser;
use futures::StreamExt as _;
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_cli::{CommandError, Invocation};
use rasm_mcp::{Router, Settings, Shared};
use rasm_telemetry::process::Program;
use rmcp::ServiceExt as _;
use rmcp::model::Implementation;
use tokio::runtime::Builder;
use tokio_util::task::TaskTracker;
use tracing_subscriber::layer::Identity;

use crate::adapter::Language;
use crate::dap::DapError;
use crate::tools::Derang;

// --- [CONSTANTS] -----------------------------------------------------------------------

const RELEASE: Duration = Duration::from_secs(20);
const INSTRUCTIONS: &str = concat!(
    "derang drives debug adapters for JavaScript and TypeScript, Python, .NET, C and C++, Rust, and Swift. ",
    "launch starts a program, module, test, or URL; attach takes a pid, an address, or a websocket; each answers a session id that every later call names, ",
    "and breakpoints given to either bind before the program runs. ",
    "An answer of a stopped session carries the stop, its frames, and the top frame's locals, or the locals that changed since the last stop in that frame. ",
    "resume steps or continues and waits for the next stop, wait answers the stop held or waits for one, read expands frames, scopes, and values, ",
    "evaluate reads an expression, and command runs a debugger console command. ",
    "detach clears every breakpoint, lets the process go, and answers the process state the kernel reports.",
);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(about = "MCP server over stdio that drives debug adapters for agents")]
struct Arguments {
    #[arg(long, default_value = ".", value_hint = clap::ValueHint::DirPath, help = "Folder whose project environment resolves adapters when a call names no folder of its own")]
    folder: Utf8PathBuf,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum DerangError {
    #[error("environment: {} unresolved, {detail}", folder)]
    Environment { folder: Utf8PathBuf, detail: String },
    #[error("missing: {program} on the PATH of {}, installed by that project's mise rows", folder)]
    Missing { program: String, folder: Utf8PathBuf },
    #[error("unstated: {what}")]
    Unstated { what: &'static str },
    #[error("session failed: {cause}")]
    Failed { cause: String },
    #[error("program exited: code {}", code.map_or_else(|| "unknown".to_owned(), |code| code.to_string()))]
    Ended { code: Option<i64> },
    #[error("session detached")]
    Released,
    #[error("no session: that id names no open session; launch or attach answers one")]
    Absent,
    #[error("no target: program {target} of this session")]
    NoTarget { target: usize },
    #[error("no frame: index {index} of the stopped thread")]
    NoFrame { index: usize },
    #[error("no thread: the program reports none")]
    NoThread,
    #[error("pause stopped in the adapter's own frame: set a breakpoint on a line that runs")]
    NoProgramFrame,
    #[error("pause ignored: no stop within {}", waited.as_secs())]
    PauseIgnored { waited: Duration },
    #[error("unsupported: the {language} adapter offers no {capability}")]
    Unsupported { capability: &'static str, language: Language },
    #[error("refused: the adapter does not declare {capability}, so it would ignore the request")]
    Refused { capability: &'static str },
    #[error("unknown filters: {}; declared: {}", unknown.join(", "), declared.join(", "))]
    Filters { unknown: Vec<String>, declared: Vec<String> },
    #[error("statement {statement:?} in {}: {}", file, if lines.is_empty() { "no line holds it".to_owned() } else { format!("lines {lines:?}, pass line or near") })]
    Statement { file: Utf8PathBuf, statement: String, lines: Vec<u32> },
    #[error("unreadable: {}, {detail}", file)]
    Source { file: Utf8PathBuf, detail: String },
    #[error("connection refused: {address}, {detail}")]
    Connect { address: SocketAddr, detail: String },
    #[error("adapter did not start: {}, {detail}", program)]
    Spawn { program: Utf8PathBuf, detail: String },
    #[error("timeout: {step} gave no answer within {} s", waited.as_secs())]
    Timeout { step: &'static str, waited: Duration },
    #[error("adapter connection closed")]
    Closed,
    #[error("stale build: {} changed after {} was built, so lines shift; build again", changed, program)]
    Stale { program: Utf8PathBuf, changed: Utf8PathBuf },
    #[error("source file: {} is a source; launch the program its build writes", program)]
    SourceProgram { program: Utf8PathBuf },
    #[error("no program: {}", program)]
    NoProgram { program: Utf8PathBuf },
    #[error("no process: {pid}")]
    NoProcess { pid: u32 },
    #[error("no CoreCLR debugger pipe: process {pid}, TMPDIR {}; an attach would leave its runtime suspended", folder)]
    Pipe { pid: u32, folder: Utf8PathBuf },
    #[error(transparent)]
    Dap(#[from] DapError),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() -> ExitCode {
    rasm_cli::run(
        Program { scopes: vec![(env!("CARGO_CRATE_NAME"), None)], .. },
        io::stderr,
        Identity::new(),
        |_: &Arguments| Builder::new_multi_thread(),
        async |Invocation { args: Arguments { folder }, executable: _, styles: _, folders: _, filter: _, parent: _, settings: _, export: _ }| {
            let mut signals = rasm_cli::signals()?;
            let tracker = TaskTracker::new();
            let folder = fs_err::canonicalize(&folder).ok().and_then(|found| Utf8PathBuf::from_path_buf(found).ok()).unwrap_or(folder);
            let settings = Settings { instructions: Some(INSTRUCTIONS.to_owned()), retention: Duration::from_hours(4), .. };
            let identity = Implementation::new(env!("CARGO_PKG_NAME"), env!("CARGO_PKG_VERSION"));
            let built = Shared::new(64, async |notifier| Router::new(identity, settings, notifier, async |routers| Derang::build(&routers, tracker.clone(), folder.clone())).await).await;
            let served = match built {
                Ok(shared) => match rasm_process::standard(None) {
                    Ok(streams) => shared.connection().serve(streams).await.map(|running| (shared, running)).map_err(|error| Report::new(error).to_string()),
                    Err(error) => Err(Report::new(error).to_string()),
                },
                Err(error) => Err(Report::new(error).to_string()),
            };
            let (shared, running) = match served {
                Ok(held) => held,
                Err(failure) => {
                    tracing::error!({ EXCEPTION_MESSAGE } = %failure, "derang did not start serving");
                    return Ok::<_, NEVec<CommandError>>(ExitCode::from(sysexits::ExitCode::Software));
                }
            };
            tokio::select! {
                _ = signals.next() => (),
                _ = running.waiting() => (),
            }
            drop(shared);
            tracker.close();
            drop(tokio::time::timeout(RELEASE, tracker.wait()).await);
            Ok(ExitCode::SUCCESS)
        },
    )
}

mod adapter;
mod dap;
mod report;
mod session;
mod tools;
