use std::borrow::Cow;
use std::net::TcpListener;
use std::path::PathBuf;

use clap::builder::NonEmptyStringValueParser;
use clap::{ArgGroup, Args, Parser, Subcommand, ValueEnum};
use rasm_ssh::forward::{Direction, Forward, parse_port};
use serde::Serialize;

use crate::commands::route::HELPER;
use crate::runner::MEMBER_ENV;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(version, about, after_help = concat!("Exit status: 0 on success, 2 for usage errors, 125 for ", env!("CARGO_PKG_NAME"), " failures."))]
pub(crate) struct Cli {
    #[arg(long, global = true, help = "Write structured JSON to stdout, with one line per frame for run and serve")]
    pub json: bool,

    #[command(subcommand)]
    pub command: Command,
}

#[derive(Debug, Subcommand)]
pub(crate) enum Command {
    #[command(about = "Wait until this workspace holds a running, connected sandbox")]
    Start,
    #[command(about = "Sync the working tree to the sandbox's checkout, run one command there, stream its output, and apply its file changes back; \
                 exits with the command's status. Without a command, sync alone")]
    Run(RunArgs),
    #[command(about = "Run a long-lived process, such as a dev server, in the sandbox's checkout until cancelled, with port forwards, exposed ports and the desktop. \
                 Without a command, hold the forwards and print the links")]
    Serve(ServeArgs),
    #[command(about = "Copy a file or directory from the sandbox to this machine (no sync)")]
    Fetch(FetchArgs),
    #[command(about = "Show this project's sandboxes with their leases and last use, active serves, forward URLs, environment drift, the base and the account's start windows")]
    Status,
    #[command(
        about = "Let go of this workspace's sandbox so another workspace may use it",
        after_help = "The sandbox keeps running until its idle time ends; only the record that ties it to this workspace is dropped. Refused while a command uses it. \
                      The next command in this workspace takes a free sandbox, or the same one if it is still free."
    )]
    Release,
    #[command(about = "Delete a sandbox at the provider and forget it, or with --base the base")]
    Rm(RmArgs),
    #[command(name = HELPER, hide = true, about = "Internal: work a command leaves to a process of its own")]
    Helper {
        #[arg(value_enum)]
        task: Task,
        project: String,
        revision: Option<String>,
    },
}

#[derive(Debug, Clone, Default, Args)]
pub(crate) struct CommandLine {
    #[arg(long, value_name = "LINE", conflicts_with = "command", help = "Run this shell line as given instead of a quoted argument list")]
    sh: Option<String>,

    #[arg(value_name = "PROGRAM [ARGS]", allow_hyphen_values = true, conflicts_with = "sh", help = "A program and its arguments, run through `[run] script`")]
    words: Vec<String>,

    #[arg(last = true, value_name = "COMMAND", help = "The command to run, after `--`. Every word is quoted")]
    command: Vec<String>,
}

impl CommandLine {
    pub(crate) fn routed(words: Vec<String>) -> Self { Self { words, ..Self::default() } }

    pub(crate) fn invocation(&self) -> Invocation<'_> {
        match (self.sh.as_deref(), self.words.as_slice(), self.command.as_slice()) {
            (Some(line), ..) => Invocation::Shell(line),
            (None, [], []) => Invocation::Sync,
            (None, [], arguments) => Invocation::Arguments(arguments),
            (None, words, []) => Invocation::Routed(Cow::Borrowed(words)),
            (None, words, literal) => Invocation::Routed(Cow::Owned([words, &["--".to_owned()], literal].concat())),
        }
    }
}

#[derive(Debug)]
pub(crate) enum Invocation<'line> {
    Sync,
    Shell(&'line str),
    Arguments(&'line [String]),
    Routed(Cow<'line, [String]>),
}

impl Invocation<'_> {
    pub(crate) fn words(&self) -> Option<&[String]> {
        match self {
            Self::Sync | Self::Shell(_) => None,
            Self::Arguments(words) => Some(words),
            Self::Routed(words) => Some(words),
        }
    }
}

#[derive(Debug, Args)]
#[command(group(ArgGroup::new("invocation").args(["sh", "words", "command"]).multiple(true)))]
#[command(after_help = "Put tool options before the command. Arguments after -- are quoted individually. Words before -- also use the project's [run] script when configured. \
A file or pipe on stdin keeps the remote command attached to the connection. \
--commit runs on a spare and retains any resulting patch under the Git directory. \
--scratch activates the project shell before entering a disposable copy of DIR. It defaults to HEAD on a spare and returns no files. \
The exit status is the command's own, 125 for a tool failure, or 130/143 after SIGINT/SIGTERM.")]
pub(crate) struct RunArgs {
    #[arg(long, value_name = "REV", help = "Run on the files of this commit in place of the working tree")]
    pub commit: Option<String>,
    #[arg(long, value_name = "DIR", requires = "invocation", help = "Run in a temporary copy of this directory with the checkout's environment")]
    pub scratch: Option<PathBuf>,
    #[arg(long, requires = "scratch", conflicts_with = "commit", help = "Prepare the scratch run from the working tree, including local edits")]
    pub working_tree: bool,
    #[command(flatten)]
    pub line: CommandLine,
}

#[derive(Debug, Args, Serialize)]
#[command(after_help = "Serve accepts the same command forms as run and syncs the checkout before starting. \
Forwarded ports last as long as their SSH session. Local forwards default to loopback, and a forward with an automatic local port defaults readiness to its remote port. \
Use status to see forwards and run to sync new edits while the server runs. A server that exits on its own returns changes to the checkout. Cancelling it drops its changes.")]
pub(crate) struct ServeArgs {
    #[arg(long, help = "Run in the sandbox desktop session. Without --ready-port, signal ready on its first visible window. Without a command, start the desktop and print its signed link")]
    pub desktop: bool,
    #[arg(
        long,
        value_name = "PORT",
        value_parser = parse_port,
        help = "Open this sandbox port at a Boat URL that carries an access token (repeatable). The service must listen on 0.0.0.0 unless --localhost is set"
    )]
    #[serde(skip)]
    pub expose: Vec<u16>,
    #[arg(long, help = "With --expose, relay to a service listening on localhost (127.0.0.1 or ::1) only")]
    #[serde(skip)]
    pub localhost: bool,
    #[arg(long = "forward", value_name = "[BIND:]LOCAL:REMOTE", value_parser = |value: &str| Forward::parse(Direction::Local, value))]
    #[arg(help = "Forward LOCAL on this machine to REMOTE on the sandbox (repeatable). Use auto:REMOTE for a free port. \
                Exports NAVGAN_FORWARD_URL (first), NAVGAN_FORWARD_URLS (space-separated) and NAVGAN_FORWARD_<REMOTEPORT>_URL before [run.env]")]
    pub forwards: Vec<Forward>,
    #[arg(long = "reverse", value_name = "[BIND:]REMOTE:LOCAL", value_parser = |value: &str| Forward::parse(Direction::Reverse, value))]
    #[arg(help = "Forward REMOTE on the sandbox to LOCAL on this machine (repeatable)")]
    pub reverses: Vec<Forward>,
    #[arg(long, value_name = "PORT", value_parser = parse_port, help = "Log once and send the event `ready` when this sandbox port listens")]
    pub ready_port: Option<u16>,
    #[arg(long, value_name = "MINUTES", default_value = "120", value_parser = parse_minutes, help = "Stop the server after this many minutes (0: never)")]
    pub max_minutes: f64,
    #[command(flatten)]
    #[serde(skip)]
    pub line: CommandLine,
    #[arg(skip)]
    #[serde(skip)]
    pub reserved: Vec<TcpListener>,
}

#[derive(Debug, thiserror::Error)]
#[error("`{0}` is not a number of minutes (0 or more)")]
struct MinutesError(String);

fn parse_minutes(value: &str) -> Result<f64, MinutesError> {
    match value.parse::<f64>() {
        Ok(minutes) if minutes.is_finite() && !minutes.is_sign_negative() => Ok(minutes),
        Ok(_) | Err(_) => Err(MinutesError(value.to_owned())),
    }
}

#[derive(Debug, Clone, Copy, ValueEnum)]
pub(crate) enum Task {
    Base,
    Supply,
}

#[derive(Debug, Args)]
#[command(after_help = "A relative source path starts at the sandbox's checkout. An existing destination directory keeps the source name inside it. \
Fetch replaces an existing file and requires --merge to update an existing directory. It follows symbolic links.")]
pub(crate) struct FetchArgs {
    #[arg(long, env = MEMBER_ENV)]
    #[arg(help = "Use this pool member for this invocation. Refused if another workspace holds it. A line handed back to the caller has the variable set to the sandbox its command ran on")]
    pub member: Option<String>,
    #[arg(long, help = "Merge a fetched directory into an existing copy, replacing matching files")]
    pub merge: bool,
    #[arg(value_parser = NonEmptyStringValueParser::new(), help = "The file or directory on the sandbox: relative to the checkout, or absolute")]
    pub path: String,
    #[arg(default_value = ".", help = "Where to put it on this machine")]
    pub dest: PathBuf,
}

#[derive(Debug, Args)]
#[command(group(ArgGroup::new("what").args(["member", "base"])))]
pub(crate) struct RmArgs {
    #[arg(help = "The sandbox to delete (name or id); defaults to this workspace's")]
    pub member: Option<String>,

    #[arg(long, help = "Delete the project's base: its saved snapshot, its record and the builder sandbox. New sandboxes start blank until the next base build")]
    pub base: bool,
}
