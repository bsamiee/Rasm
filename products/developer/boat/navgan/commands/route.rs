use core::future::ready;
use core::time::Duration;
use core::{iter, mem};
use std::ffi::{OsStr, OsString};
use std::io::IsTerminal as _;
use std::os::unix::fs::MetadataExt as _;
use std::os::unix::process::{CommandExt as _, ExitStatusExt as _};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::{env, io};

use clap_lex::{ArgCursor, RawArgs};
use futures::FutureExt as _;
use itertools::Itertools as _;
use jiff::Timestamp;
use rasm_processes::{Group, executable, stdio};
use rustix::process::getuid;
use tokio::runtime::Handle;
use tokio::time::Instant;

use super::{CommandError, run, shards};
use crate::cli::{Invocation, RunArgs};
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

pub(super) const READ_ENV: &str = "NAVGAN_ROUTE";
const LOCAL_ENV: &str = "NAVGAN";

// --- [TYPES] ---------------------------------------------------------------------------

struct Linked<'args> {
    name: &'args OsStr,
    executable: PathBuf,
    cwd: PathBuf,
}

impl Linked<'_> {
    fn route(&self, raw: &RawArgs, mut cursor: ArgCursor) -> Result<u8, AppError> {
        let local = env::var_os(LOCAL_ENV).is_some();
        let excluded = matches!(self.name.to_str(), Some("git" | "ssh" | "sh" | "bash" | "nix"));
        let interactive = env::var_os(READ_ENV).is_some() || io::stdin().is_terminal() || io::stdout().is_terminal() || io::stderr().is_terminal();
        let remote = (interactive && !local && !excluded).then(|| configured(&self.cwd)).transpose()?.flatten();
        let prefer_local = remote.as_ref().is_none_or(|(_, _, project)| project.config.run.local.iter().any(|row| opens_with(iter::once(self.name).chain(raw.remaining(&mut cursor.clone())), row)));
        let native = prefer_local.then(|| self.next()).flatten();
        let args = raw.remaining(&mut cursor);
        match (native, remote) {
            (Some((program, path)), selected) => {
                let environment = (local || selected.is_some()).then(|| [(LOCAL_ENV, OsString::from("1")), ("PATH", path)]);
                let source = Command::new(&program).args(args).envs(environment.into_iter().flatten()).exec();
                Ok(not_started(program, source))
            }
            (None, Some((paths, workspace, project))) => {
                let words = iter::once(self.name)
                    .chain(args)
                    .map(|word| word.to_str().map(str::to_owned).ok_or_else(|| TransferError::io("decoding command arguments as UTF-8")(io::ErrorKind::InvalidData.into())))
                    .collect::<Result<Vec<_>, _>>()?;
                Context::within(Output::Text, paths, |ctx| invoke(ctx, &Invocation::Routed(words), None, Some(self), || Ok((workspace, project))))
            }
            (None, None) => {
                Output::Text.error(&CommandError::NoProgram { program: self.name.to_owned() }.into());
                Ok(127)
            }
        }
    }

    fn hand_back(&self, ctx: &Context, member: &str, call: &Call) -> u8 {
        let line = &call.command;
        output::note(format_args!("the command handed `{line}` back to this machine; running it here"));
        let (started, began) = (Timestamp::now(), Instant::now());
        let path = self.search_path().map(|path| ("PATH", path));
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
                    Err(source) => Ok(not_started("sh".into(), source)),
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

    fn search_path(&self) -> Option<OsString> {
        let configured = env::var_os("PATH")?;
        let mut paths =
            executable::paths_excluding(&configured, &self.cwd, self.name, &self.executable).inspect_err(|error| output::note(format_args!("cannot resolve linked paths: {error}"))).ok()?.peekable();
        paths.peek()?;
        env::join_paths(paths).inspect_err(|error| output::note(format_args!("cannot rebuild PATH: {error}"))).ok()
    }

    fn next(&self) -> Option<(PathBuf, OsString)> {
        let search = self.search_path()?;
        match which::which_in(self.name, Some(&search), &self.cwd) {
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

pub(crate) fn linked() -> Option<Result<u8, AppError>> {
    let arguments = RawArgs::from_args();
    let mut cursor = arguments.cursor();
    let name = Path::new(arguments.next_os(&mut cursor)?).file_name()?;
    let executable = system::own_executable().inspect_err(|error| output::note(format_args!("cannot resolve executable: {error}"))).ok()?;
    (executable.file_name() != Some(name)).then(|| Linked { name, executable, cwd: current_directory()? }.route(&arguments, cursor))
}

pub(super) fn explicit(ctx: &Context, args: RunArgs) -> Result<u8, AppError> {
    match args.line.into_invocation() {
        None => super::sync::run(ctx, args.commit.as_deref()),
        Some(invocation) => {
            let revision = args.commit.as_deref().or((args.scratch.is_some() && !args.working_tree).then_some("HEAD"));
            invoke(ctx, &invocation, args.scratch, None, || Workspace::open(&ctx.paths, revision))
        }
    }
}

pub(super) fn opens_with<'word>(words: impl Iterator<Item = &'word OsStr>, row: &str) -> bool {
    let mut words = words.scan(false, |value, word| {
        let bytes = word.as_encoded_bytes();
        let option = bytes.starts_with(b"-");
        Some((word, mem::replace(value, option && !bytes.contains(&b'=')) || option))
    });
    row.split_whitespace().all(|stated| words.find(|&(word, skipped)| word == stated || !skipped).is_some_and(|(word, _)| word == stated))
}

fn invoke(ctx: &Context, invocation: &Invocation, scratch: Option<PathBuf>, linked: Option<&Linked<'_>>, open: impl FnOnce() -> Result<(Workspace, Definition), AppError>) -> Result<u8, AppError> {
    let input = stdio::is_file_or_pipe(io::stdin()).map_err(TransferError::io("reading standard input"))?;
    let prepared = open();
    let split = prepared.as_ref().ok().filter(|_| !input && scratch.is_none()).and_then(|(workspace, project)| shards::of(ctx, workspace, project, invocation));
    match split {
        Some(split) => shards::run(ctx, &split),
        None => {
            let (root, paths) = linked.zip(prepared.as_ref().ok()).map_or_default(|(link, (workspace, _))| (Some(workspace.key()), outside(invocation.words(), &workspace.worktree.root, &link.cwd)));
            let caller = Caller { scratch, input, root, paths, ..Caller::default() };
            let (status, Record { hand_back, execution: Execution { sandbox, call, .. }, .. }) = run::execute(ctx, invocation, None, caller, prepared);
            let handed = match (linked, hand_back, sandbox) {
                (Some(link), Some(command), Some(remote)) => Some(link.hand_back(ctx, &remote.member, &Call { kind: RecordKind::Local, command, ..call })),
                _ => None,
            };
            Ok(handed.filter(|_| status == 0).unwrap_or(status))
        }
    }
}

fn configured(cwd: &Path) -> Result<Option<(Paths, Workspace, Definition)>, AppError> {
    let paths = Paths::from_env().inspect_err(|error| output::note(format_args!("cannot locate account settings: {error}"))).ok();
    let account = paths.as_ref().map(account::load).transpose()?.filter(account::Profile::has_machine);
    let discovered = account.as_ref().map(|_| Workspace::discover(cwd)).transpose()?.flatten();
    let project = match account.zip(discovered) {
        Some((profile, workspace)) => workspace.configured(profile)?.map(|project| (workspace, project)),
        None => None,
    };
    Ok(paths.zip(project).map(|(folders, (workspace, project))| (folders, workspace, project)))
}

fn not_started(program: PathBuf, source: io::Error) -> u8 {
    Output::Text.error(&CommandError::NotStarted { program, source }.into());
    126
}

fn outside(args: &[String], root: &Path, cwd: &Path) -> Vec<PathBuf> {
    let user = getuid().as_raw();
    let writable = |folder: std::fs::Metadata| folder.is_dir() && ((folder.uid() == user && folder.mode() & 0o200 != 0) || folder.mode() & 0o002 != 0);
    let owned = |path: &Path| match fs_err::metadata(path) {
        Ok(found) => found.uid() == user,
        Err(_) => path.parent().is_some_and(|parent| fs_err::metadata(parent).is_ok_and(writable)),
    };
    args.iter()
        .skip(1)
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
