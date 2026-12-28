use core::future::ready;
use core::iter;
use core::time::Duration;
use std::ffi::{OsStr, OsString};
use std::io::IsTerminal as _;
use std::os::unix::fs::MetadataExt as _;
use std::os::unix::process::{CommandExt as _, ExitStatusExt as _};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};
use std::{env, io};

use clap_lex::{ArgCursor, RawArgs};
use futures::FutureExt as _;
use itertools::Itertools as _;
use jiff::Timestamp;
use rasm_processes::{Group, executable, stdio};
use rustix::process::getuid;
use tokio::runtime::Handle;
use tokio::time::Instant;

use super::{CommandError, shards};
use crate::cli::CommandLine;
use crate::errors::{AppError, EXIT_TOOL_FAILURE};
use crate::output::{self, Output};
use crate::paths::Paths;
use crate::project::{Definition, Workspace, current_directory};
use crate::runner::MEMBER_ENV;
use crate::runs::{self, Call, Completion, Execution, Record, RecordKind, Timing};
use crate::sync::Caller;
use crate::transport::TransferError;
use crate::{Context, account, system, telemetry};

// --- [VALUES] --------------------------------------------------------------------------

const LOCAL_ENV: &str = "NAVGAN";
pub(crate) const HELPER: &str = "__helper";
pub(super) const READ_ENV: &str = "NAVGAN_ROUTE";

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) struct Linked {
    name: OsString,
    executable: PathBuf,
    arguments: RawArgs,
    cursor: ArgCursor,
}

impl Linked {
    pub(crate) fn called() -> Option<Self> {
        let arguments = RawArgs::from_args();
        let mut cursor = arguments.cursor();
        let name = Path::new(arguments.next_os(&mut cursor)?).file_name()?.to_owned();
        let executable = system::own_executable().inspect_err(|error| output::note(format_args!("cannot resolve executable: {error}"))).ok()?;
        (executable.file_name() != Some(&name)).then_some(Self { name, executable, arguments, cursor })
    }

    pub(crate) fn run(mut self) -> ExitCode {
        let out = Output::default();
        let args = self.arguments.remaining(&mut self.cursor).collect_vec();
        ExitCode::from(self.route(out, &args).unwrap_or_else(|error| {
            out.error(&error);
            EXIT_TOOL_FAILURE
        }))
    }

    fn route(&self, out: Output, args: &[&OsStr]) -> Result<u8, AppError> {
        let local = env::var_os(LOCAL_ENV).is_some();
        let cwd = current_directory()?;
        let excluded = matches!(self.name.to_str(), Some("git" | "ssh" | "sh" | "bash" | "nix"));
        let interactive = env::var_os(READ_ENV).is_some() || io::stdin().is_terminal() || io::stdout().is_terminal() || io::stderr().is_terminal();
        let remote = (interactive && !local && !excluded).then(|| configured(&cwd)).transpose()?.flatten();
        let invocation = iter::once(self.name.as_os_str()).chain(args.iter().copied());
        let prefer_local = remote.as_ref().is_none_or(|(_, _, project)| project.config.run.local.iter().any(|row| opens_with(invocation.clone(), row)));
        let native = prefer_local.then(|| self.next(&cwd)).flatten();
        match (native, remote) {
            (Some((program, path)), selected) => Ok(exec(out, program, args, (local || selected.is_some()).then_some(path))),
            (None, Some((paths, workspace, project))) => {
                let words = invocation
                    .map(|word| word.to_str().map(str::to_owned).ok_or_else(|| TransferError::io("decoding command arguments as UTF-8")(io::ErrorKind::InvalidData.into())))
                    .collect::<Result<Vec<_>, _>>()?;
                Context::within(out, paths, |ctx| self.sandboxed(ctx, workspace, project, &cwd, words))
            }
            (None, None) => {
                out.error(&CommandError::NoProgram { program: self.name.clone() }.into());
                Ok(127)
            }
        }
    }

    fn sandboxed(&self, ctx: &Context, workspace: Workspace, project: Definition, cwd: &Path, words: Vec<String>) -> Result<u8, AppError> {
        let input = stdio::is_file_or_pipe(io::stdin()).map_err(TransferError::io("reading standard input"))?;
        let split = (!input).then(|| shards::of(ctx, &workspace, &project, &words, || project.routed_command(&words))).flatten();
        match split {
            Some(split) => shards::run(ctx, &split),
            None => {
                let caller = Caller { input, root: Some(workspace.key()), paths: outside(&words[1..], &workspace.worktree.root, cwd), ..Caller::default() };
                let routed = CommandLine::routed(words);
                let (status, Record { end, hand_back, execution: Execution { sandbox, call, .. }, exit_code, .. }) =
                    super::run::execute(ctx, &routed.invocation(), None, caller, Ok((workspace, project)));
                let handed = end
                    .filter(|finished| !finished.outcome.cancelled)
                    .and(exit_code)
                    .and(hand_back)
                    .zip(sandbox)
                    .map(|(line, remote)| self.hand_back(ctx, cwd, &remote.member, &Call { kind: RecordKind::Local, command: line, ..call }));
                Ok(handed.filter(|_| status == 0).unwrap_or(status))
            }
        }
    }

    fn hand_back(&self, ctx: &Context, cwd: &Path, member: &str, call: &Call) -> u8 {
        let line = &call.command;
        output::note(format_args!("the command handed `{line}` back to this machine; running it here"));
        let (started, began) = (Timestamp::now(), Instant::now());
        let path = self.search_path(cwd).map(|path| ("PATH", path));
        let mut command = Command::new("sh");
        command.args(["-c", line]).env(LOCAL_ENV, "1").env(MEMBER_ENV, member).envs(path);
        let handed = crate::signals::install()
            .and_then(|interrupts| {
                let grace = Duration::from_secs(2);
                match Group::spawn(command.into(), grace) {
                    Ok(group) => {
                        let stopped = interrupts.raised().map(|_| Duration::ZERO);
                        let (finished, _) = Handle::current().block_on(group.reap(grace, stopped, ready(()))).map_err(TransferError::io("waiting for the local command"))?;
                        let status = finished.code().or(finished.signal().map(|signal| 128 + signal)).and_then(i32::checked_cast::<u8>);
                        Ok(interrupts.exit_status().or(status).unwrap_or(EXIT_TOOL_FAILURE))
                    }
                    Err(source) => Ok(not_started(ctx.out, "sh".into(), source)),
                }
            })
            .unwrap_or_else(|error| {
                ctx.out.error(&error.into());
                EXIT_TOOL_FAILURE
            });
        let local = Completion { timing: Timing { started, elapsed: began.elapsed() }, call, exit_code: handed, shards: None };
        runs::append(&ctx.paths, &local).unwrap_or_else(|error| output::note(format_args!("could not record the local run: {error}")));
        telemetry::emit_completion(&local);
        handed
    }

    fn search_path(&self, cwd: &Path) -> Option<OsString> {
        let configured = env::var_os("PATH")?;
        let mut paths =
            executable::paths_excluding(&configured, cwd, &self.name, &self.executable).inspect_err(|error| output::note(format_args!("cannot resolve linked paths: {error}"))).ok()?.peekable();
        paths.peek()?;
        env::join_paths(paths).inspect_err(|error| output::note(format_args!("cannot rebuild PATH: {error}"))).ok()
    }

    fn next(&self, cwd: &Path) -> Option<(PathBuf, OsString)> {
        let search = self.search_path(cwd)?;
        match which::which_in(&self.name, Some(&search), cwd) {
            Ok(program) => Some((program, search)),
            Err(which::Error::CannotFindBinaryPath) => None,
            Err(error) => {
                output::note(format_args!("cannot locate {}: {error}", self.name.display()));
                None
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn configured(cwd: &Path) -> Result<Option<(Paths, Workspace, Definition)>, AppError> {
    let paths = Paths::from_env().inspect_err(|error| output::note(format_args!("cannot locate account settings: {error}"))).ok();
    let account = paths.as_ref().map(account::load).transpose()?.filter(account::Account::has_machine);
    let discovered = account.as_ref().map(|_| Workspace::discover(cwd)).transpose()?.flatten();
    let project = match account.zip(discovered) {
        Some((profile, workspace)) => workspace.configured(profile)?.map(|project| (workspace, project)),
        None => None,
    };
    Ok(paths.zip(project).map(|(folders, (workspace, project))| (folders, workspace, project)))
}

fn exec(out: Output, program: PathBuf, args: &[&OsStr], local_path: Option<OsString>) -> u8 {
    let environment = local_path.map(|path| [(LOCAL_ENV, OsString::from("1")), ("PATH", path)]);
    let source = Command::new(&program).args(args).envs(environment.into_iter().flatten()).exec();
    not_started(out, program, source)
}

fn not_started(out: Output, program: PathBuf, source: io::Error) -> u8 {
    out.error(&CommandError::NotStarted { program, source }.into());
    126
}

pub(super) fn opens_with<'word>(words: impl Iterator<Item = &'word OsStr> + Clone, row: &str) -> bool {
    let option = |word: &OsStr| word.as_encoded_bytes().starts_with(b"-");
    let valued = |word: &OsStr| option(word) && !word.as_encoded_bytes().contains(&b'=');
    let mut words = iter::once(None).chain(words.clone().map(Some)).zip(words);
    row.split_whitespace().all(|stated| {
        let found = words.find(|&(before, word)| word == stated || !(option(word) || before.is_some_and(valued)));
        found.is_some_and(|(_, word)| word == stated)
    })
}

fn outside(args: &[String], root: &Path, cwd: &Path) -> Vec<PathBuf> {
    let user = getuid().as_raw();
    let writable = |folder: std::fs::Metadata| folder.is_dir() && ((folder.uid() == user && folder.mode() & 0o200 != 0) || folder.mode() & 0o002 != 0);
    let owned = |path: &Path| match fs_err::metadata(path) {
        Ok(found) => found.uid() == user,
        Err(_) => path.parent().is_some_and(|parent| fs_err::metadata(parent).is_ok_and(writable)),
    };
    args.iter()
        .flat_map(|arg| iter::once(arg.as_str()).chain(arg.split_once('=').map(|(_, value)| value)))
        .filter(|word| !word.is_empty())
        .map(|word| {
            let path = cwd.join(word);
            match path.normalize_lexically() {
                Ok(normalized) => normalized,
                Err(_) => path,
            }
        })
        .filter(|path| !path.starts_with(root) && owned(path))
        .sorted()
        .dedup_by(|parent, path| path.starts_with(parent))
        .collect()
}
