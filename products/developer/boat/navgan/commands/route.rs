use core::iter;
use std::ffi::{OsStr, OsString};
use std::io::IsTerminal as _;
use std::os::unix::fs::MetadataExt as _;
use std::os::unix::process::{CommandExt as _, ExitStatusExt as _};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};
use std::time::{Instant, SystemTime};
use std::{env, io};

use itertools::Itertools as _;
use rasm_processes::{executable, stdio};
use rustix::process::getuid;

use super::{CommandError, shards};
use crate::cli::{CommandLine, RunArgs};
use crate::errors::{AppError, EXIT_TOOL_FAILURE, Failure};
use crate::output::{self, Output, Seconds};
use crate::paths::Paths;
use crate::project::{Definition, Workspace};
use crate::runner::MEMBER_ENV;
use crate::runs::{self, Call, Local, Record};
use crate::sync::Caller;
use crate::{Context, account, system, telemetry};

// --- [VALUES] --------------------------------------------------------------------------

const LOCAL_ENV: &str = "BOATPARTY";
pub(crate) const HELPER: &str = "__helper";
pub(super) const READ_ENV: &str = "BOATPARTY_ROUTE";
const OWN_TOOLS: [&str; 5] = ["git", "ssh", "sh", "bash", "nix"];
const EXIT_NOT_FOUND: u8 = 127;
const EXIT_NOT_STARTED: u8 = 126;

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) struct Linked {
    name: OsString,
    executable: PathBuf,
}

impl Linked {
    pub(crate) fn called() -> Option<Self> {
        let (called, executable) = (env::args_os().next()?, system::own_executable().ok()?);
        let name = Path::new(&called).file_name()?;
        (executable.file_name() != Some(name)).then(|| Self { name: name.to_owned(), executable })
    }

    pub(crate) fn run(&self) -> ExitCode {
        let args = env::args_os().skip(1).collect_vec();
        let out = Output::default();
        ExitCode::from(self.route(out, &args).unwrap_or_else(|error| {
            out.error(&error);
            match error.cause.as_ref() {
                Failure::Command(CommandError::NoProgram(_)) => EXIT_NOT_FOUND,
                Failure::Command(CommandError::NotStarted { .. }) => EXIT_NOT_STARTED,
                _ => EXIT_TOOL_FAILURE,
            }
        }))
    }

    fn route(&self, out: Output, args: &[OsString]) -> Result<u8, AppError> {
        let local = env::var_os(LOCAL_ENV).is_some();
        let eligible = !OWN_TOOLS.iter().any(|tool| self.name == *tool)
            && !(local && env::var_os(MEMBER_ENV).is_some())
            && (env::var_os(READ_ENV).is_some() || io::stdin().is_terminal() || io::stdout().is_terminal() || io::stderr().is_terminal());
        let selected = eligible.then(|| Paths::from_env().ok()).flatten().map(|paths| account::load(&paths).map(|account| (paths, account)));
        let connected = match selected {
            Some(Err(_)) if local => None,
            loaded => loaded.transpose()?,
        }
        .filter(|(_, account)| account.has_machine())
        .and_then(|(paths, account)| Some((paths, Workspace::defined()?, env::current_dir().and_then(fs_err::canonicalize).ok()?, account)));
        let absent = || CommandError::NoProgram(self.name.to_string_lossy().into_owned()).into();
        match connected {
            None => Err(env::current_dir().ok().and_then(|cwd| self.next(&cwd)).map_or_else(absent, |(program, _)| exec(program, args, None))),
            Some((_, _, cwd, _)) if local => Err(self.next(&cwd).map_or_else(absent, |(program, path)| exec(program, args, Some(path)))),
            Some((paths, workspace, cwd, account)) => {
                let project = workspace.load_with(account)?;
                let words = iter::once(&self.name).chain(args).map(|word| word.to_string_lossy().into_owned()).collect_vec();
                match project.config.run.local.iter().any(|row| opens_with(&words, row)).then(|| self.next(&cwd)).flatten() {
                    Some((program, path)) => Err(exec(program, args, Some(path))),
                    None => Context::within(out, paths, |ctx| self.sandboxed(ctx, workspace, project, &cwd, words, args)),
                }
            }
        }
    }

    fn sandboxed(&self, ctx: &Context, workspace: Workspace, project: Definition, cwd: &Path, words: Vec<String>, original: &[OsString]) -> Result<u8, AppError> {
        match shards::of(ctx, &workspace, &project, &words) {
            Some(split) => shards::run(ctx, split.length, &split),
            None => {
                let args = RunArgs { commit: None, line: CommandLine::routed(words) };
                let below = cwd.strip_prefix(&workspace.root).ok().filter(|below| !below.as_os_str().is_empty());
                let caller = Caller {
                    directory: below.map(|below| below.to_string_lossy().into_owned()),
                    input: stdio::is_file_or_pipe(io::stdin()).unwrap_or_default(),
                    root: Some(workspace.root.to_string_lossy().into_owned()),
                    paths: outside(original, &workspace.root, cwd),
                    ..Caller::default()
                };
                let (status, Record { end, sandbox, call, .. }) = super::run::execute(ctx, &args, None, caller, Some((workspace, project)));
                let handed = end.filter(|end| !end.outcome.cancelled).and_then(|end| end.hand_back).zip(sandbox);
                let handed = handed.map(|(line, sandbox)| self.hand_back(ctx, cwd, &sandbox.member, Call { kind: "local", command: line, ..call }));
                Ok(handed.filter(|_| status == 0).unwrap_or(status))
            }
        }
    }

    fn hand_back(&self, ctx: &Context, cwd: &Path, member: &str, call: Call) -> u8 {
        let line = &call.command;
        output::note(format_args!("the command handed `{line}` back to this machine; running it here"));
        let (started, at, began) = (SystemTime::now(), runs::rfc3339(system::now_ms()), Instant::now());
        let path = self.search_path(cwd).map(|path| ("PATH", path));
        let handed = match Command::new("sh").args(["-c", line]).env(LOCAL_ENV, "1").env(MEMBER_ENV, member).envs(path).status() {
            Ok(finished) => finished.code().or_else(|| finished.signal().map(|signal| 128 + signal)).and_then(|code| u8::try_from(code).ok()).unwrap_or(EXIT_TOOL_FAILURE),
            Err(source) => {
                ctx.out.error(&CommandError::NotStarted { program: "sh".into(), source }.into());
                EXIT_NOT_STARTED
            }
        };
        let local = Local { at, call, exit_code: Some(handed), seconds: Seconds::since(began) };
        drop(runs::append(&ctx.paths, &local));
        telemetry::emit_local(&local, started);
        handed
    }

    fn search_path(&self, cwd: &Path) -> Option<OsString> {
        let configured = env::var_os("PATH")?;
        let mut paths = executable::paths_without_executable(&configured, cwd, &self.name, &self.executable).ok()?.peekable();
        paths.peek()?;
        env::join_paths(paths).ok()
    }

    fn next(&self, cwd: &Path) -> Option<(PathBuf, OsString)> {
        let search = self.search_path(cwd)?;
        Some((which::which_in(&self.name, Some(&search), cwd).ok()?, search))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn exec(program: PathBuf, args: &[OsString], local_path: Option<OsString>) -> AppError {
    let environment = local_path.map(|path| [(LOCAL_ENV, OsString::from("1")), ("PATH", path)]);
    let source = Command::new(&program).args(args).envs(environment.into_iter().flatten()).exec();
    CommandError::NotStarted { program, source }.into()
}

pub(super) fn opens_with(words: &[String], row: &str) -> bool {
    let valued = |word: &String| word.starts_with('-') && !word.contains('=');
    let mut words = iter::once(None).chain(words.iter().map(Some)).zip(words);
    row.split_whitespace().all(|stated| {
        let found = words.find(|(before, word)| *word == stated || !(word.starts_with('-') || before.is_some_and(valued)));
        found.is_some_and(|(_, word)| word == stated)
    })
}

fn outside(args: &[OsString], root: &Path, cwd: &Path) -> Vec<PathBuf> {
    let user = getuid().as_raw();
    args.iter()
        .flat_map(|arg| [Some(PathBuf::from(arg)), arg.to_string_lossy().split_once('=').map(|(_, value)| value.into())])
        .flatten()
        .filter(|word| !word.as_os_str().is_empty())
        .map(|word| {
            let path = cwd.join(word);
            path.normalize_lexically().unwrap_or(path)
        })
        .filter(|path| !path.starts_with(root) && is_owned(path, user))
        .collect()
}

fn is_owned(path: &Path, user: u32) -> bool {
    match fs_err::metadata(path) {
        Ok(found) => found.uid() == user,
        Err(_) => path.parent().and_then(|parent| fs_err::metadata(parent).ok()).is_some_and(|folder| {
            let mode = folder.mode();
            folder.is_dir() && ((folder.uid() == user && mode & 0o200 != 0) || mode & 0o002 != 0)
        }),
    }
}
