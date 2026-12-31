#![feature(async_fn_track_caller)]

use core::iter;
use core::num::ParseIntError;
use core::panic::{AssertUnwindSafe, Location};
use core::str::Utf8Error;
use core::time::Duration;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::{io, panic};

use backon::{BlockingRetryable as _, ConstantBuilder, Retryable as _};
use futures::FutureExt as _;
use itertools::Itertools as _;
use rasm_testing::process::isolated;
use rasm_testing::scope::{Scope, scoped};
use rmcp::model::{CallToolRequestParams, ContentBlock, JsonObject};
use rmcp::service::{ClientInitializeError, QuitReason, ServiceError};
use rmcp::transport::TokioChildProcess;
use rmcp::{Peer, RoleClient, ServiceExt as _, object};
use rstest::rstest;
use serde_json::Value;
use sysinfo::{Pid, Process, ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::process::Command;
use tokio::{task, time};
use url::Url;

// --- [VALUES] --------------------------------------------------------------------------

const RETRIES: ConstantBuilder = ConstantBuilder::new().with_delay(Duration::from_millis(250)).with_max_times(80);
const WAIT: Duration = Duration::from_mins(1);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, derive_more::Display)]
#[display(rename_all = "lowercase")]
enum Native {
    Cpp,
    Rust,
    #[cfg(target_os = "macos")]
    Swift,
}

#[derive(Debug, Clone, Copy, derive_more::Display)]
#[display(rename_all = "lowercase")]
enum Language {
    Javascript,
    Python,
    Dotnet,
    Native(Native),
}

impl Language {
    async fn program(self, source: PathBuf, folder: &Path) -> Result<PathBuf, TestError> {
        let compile = async |compiler: &str, flags: &[&str]| {
            let program = folder.join("program");
            ran(Command::new(compiler).args(flags).arg(&source).arg("-o").arg(&program)).await?;
            Ok(program)
        };
        match self {
            Self::Javascript | Self::Python => Ok(source),
            Self::Dotnet => {
                let target = ran(Command::new("dotnet").arg("msbuild").arg(source.with_file_name("Derang.Fixture.csproj")).arg("-getProperty:TargetPath")).await?;
                Ok(PathBuf::from(str::from_utf8(&target)?.trim()))
            }
            Self::Native(Native::Rust) => Ok(PathBuf::from(env!("CARGO_BIN_EXE_derang-fixture"))),
            Self::Native(Native::Cpp) => compile("clang++", &[&format!("@{}", source.with_file_name("compile_flags.txt").display())]).await,
            #[cfg(target_os = "macos")]
            Self::Native(Native::Swift) => compile("xcrun", &["swiftc", "-g", "-Onone"]).await,
        }
    }
}

#[derive(derive_more::Display)]
#[display("{}", self.text().format("\n"))]
struct Answer(Vec<ContentBlock>);

impl Answer {
    #[track_caller]
    fn session(&self) -> Result<&str, TestError> { self.values("session").next().ok_or(TestError::Missing(Location::caller())) }

    fn values(&self, label: &'static str) -> impl Iterator<Item = &str> { self.rows(label).map(|row| row.split_once(", ").map_or(row, |(value, _)| value)) }

    fn rows(&self, label: &'static str) -> impl Iterator<Item = &str> { self.text().flat_map(str::lines).filter_map(move |line| line.strip_prefix(label)?.strip_prefix(": ")) }

    fn text(&self) -> impl Iterator<Item = &str> { self.0.iter().filter_map(ContentBlock::as_text).map(|block| block.text.as_str()) }
}

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
enum TestError {
    Io(io::Error),
    Utf8(Utf8Error),
    Initialize(Box<ClientInitializeError>),
    Service(ServiceError),
    Join(task::JoinError),
    Elapsed(time::error::Elapsed),
    ParsePid(ParseIntError),
    Inspector(url::ParseError),
    Sysinfo(sysinfo::Error),
    #[display("breakpoint marker {marker} matched {matches} lines in {}, expected one", file.display())]
    Statement {
        file: PathBuf,
        marker: &'static str,
        matches: usize,
    },
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
    #[display("{language}: closed server left processes: {left:?}")]
    Leftover {
        language: Language,
        left: Vec<(Pid, Option<PathBuf>)>,
    },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn ran(command: &mut Command) -> Result<Vec<u8>, TestError> {
    let output = command.stdin(Stdio::null()).kill_on_drop(true).output().await?;
    assert!(output.status.success(), "{command:?} exited with {}\n{}\n{}", output.status, String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
    Ok(output.stdout)
}

// --- [FIXTURES] ------------------------------------------------------------------------

struct Fixture<'run> {
    peer: &'run Peer<RoleClient>,
    language: Language,
    expression: &'run str,
    folder: &'run Path,
    program: &'run Path,
    location: String,
}

impl Fixture<'_> {
    #[track_caller]
    async fn call(&self, tool: &'static str, arguments: JsonObject) -> Result<Answer, TestError> {
        let result = self.peer.call_tool(CallToolRequestParams::new(tool).with_arguments(arguments)).await?;
        let answer = Answer(result.content);
        assert_ne!(result.is_error, Some(true), "{tool}: {answer}");
        Ok(answer)
    }

    #[track_caller]
    async fn assert_stop(&self, session: &str, stop: &Answer, expected: &str) -> Result<(), TestError> {
        let frame = stop.rows("frame 0").any(|row| {
            iter::successors(Some(row), |&tail| tail.split_once(", ").map(|(_, next)| next))
                .skip(1)
                .filter_map(|tail| tail.strip_prefix(&self.location))
                .any(|rest| rest.is_empty() || rest.starts_with(", "))
        });
        assert!(frame, "{}:\n{stop}", self.location);
        let evaluated = self.call("evaluate", object!({ "session": session, "expression": self.expression })).await?;
        assert_eq!(evaluated.values("result").next(), Some(expected), "{} at {}:\n{evaluated}", self.expression, self.location);
        Ok(())
    }
}

fn drained(folder: &Path, language: Language) -> Result<(), TestError> {
    let mut system = System::new()?;
    let ended = || {
        system.refresh_processes_specifics(ProcessesToUpdate::All, true, ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always));
        let pids = system.processes().values().filter(|process| process.cwd().is_some_and(|cwd| cwd.starts_with(folder))).map(Process::pid).collect_vec();
        pids.is_empty().ok_or(pids)
    };
    ended.retry(RETRIES).call().map_err(|pids| {
        system.refresh_processes_specifics(ProcessesToUpdate::Some(&pids), true, ProcessRefreshKind::nothing().with_exe(UpdateKind::Always));
        let left = pids.into_iter().map(|pid| (pid, system.process(pid).and_then(Process::exe).map(Path::to_owned))).collect();
        TestError::Leftover { language, left }
    })
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::javascript(Language::Javascript, "app.ts", "const following = value + names.length;")]
#[case::python(Language::Python, "app.py", "following = value + len(names)")]
#[case::dotnet(Language::Dotnet, "Program.cs", "int following = value + names.Length;")]
#[case::cpp(Language::Native(Native::Cpp), "main.cpp", "return report(following);")]
#[case::rust(Language::Native(Native::Rust), "main.rs", "let following = step_index + names.len();", "step_index * 10")]
#[cfg_attr(target_os = "macos", case::swift(Language::Native(Native::Swift), "main.swift", "// @breakpoint"))]
#[tokio::test(flavor = "multi_thread")]
async fn statement_breakpoint(
    #[case] language: Language,
    #[case] filename: &str,
    #[case] marker: &'static str,
    #[case(default("value * 10"))] expression: &str,
    #[values(launched_program_stops_at_its_statement_continues_and_restarts, attached_program_under_its_own_tmpdir_stops_and_runs_on_once_detached)] run: impl AsyncFnOnce(
        &Fixture<'_>,
        JsonObject,
    )
        -> Result<(), TestError>,
) -> Result<(), Scope> {
    scoped(Path::new("/tmp"), async |held: &Path| -> Result<(), TestError> {
        let folder = fs_err::tokio::canonicalize(held).await?;
        let name = language.to_string();
        let file = Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures").join(&name).join(filename);
        let source = fs_err::tokio::read_to_string(&file).await?;
        let locations = source.lines().map(str::trim).enumerate().filter(|(_, line)| line.ends_with(marker));
        let (index, statement) = locations.exactly_one().map_err(|matches| TestError::Statement { file: file.clone(), marker, matches: matches.count() })?;
        let location = format!("{}:{}", file.display(), index + 1);
        let start = object!({ "language": name, "breakpoints": [{ "file": file, "statement": statement }] });

        let program = language.program(file, &folder).await?;
        let exercise = async {
            let transport = TokioChildProcess::new(isolated(env!("CARGO_BIN_FILE_DERANG"), &folder)?)?;
            let client = ().serve(transport).await.map_err(Box::new)?;
            let fixture = Fixture { peer: client.peer(), language, expression, folder: &folder, program: &program, location };
            let tested = AssertUnwindSafe(async { run(&fixture, start).await }).catch_unwind().await;
            Ok::<_, TestError>((tested, client.cancel().await))
        };
        let finished = AssertUnwindSafe(exercise).catch_unwind().await;
        let remaining = task::spawn_blocking(move || drained(&folder, language)).await;
        let (tested, shutdown) = finished.unwrap_or_else(|panicked| panic::resume_unwind(panicked))?;
        tested.unwrap_or_else(|panicked| panic::resume_unwind(panicked))?;
        match shutdown? {
            QuitReason::JoinError(error) => Err(error.into()),
            _ => remaining?,
        }
    })
    .await
}

async fn launched_program_stops_at_its_statement_continues_and_restarts(fixture: &Fixture<'_>, mut start: JsonObject) -> Result<(), TestError> {
    start.extend(object!({ "action": "launch", "program": fixture.program, "cwd": fixture.folder, "wait_seconds": WAIT.as_secs() }));
    let launched = fixture.call("session", start).await?;
    let session = launched.session()?;
    fixture.assert_stop(session, &launched, "0").await?;

    let continued = fixture.call("resume", object!({ "session": session, "action": "continue", "wait_seconds": WAIT.as_secs() })).await?;
    fixture.assert_stop(session, &continued, "10").await?;
    let first_pass = async || {
        let output = fixture.call("read", object!({ "session": session, "of": "output" })).await?;
        output.text().flat_map(str::lines).any(|line| line.trim_start().split(", ").next() == Some("output: 3")).ok_or_else(|| TestError::Missing(Location::caller()))
    };
    first_pass.retry(RETRIES).await?;

    let restarted = fixture.call("session", object!({ "session": session, "action": "restart" })).await?;
    fixture.assert_stop(session, &restarted, "0").await?;

    fixture.call("session", object!({ "session": session, "action": "detach", "ending": "terminate" })).await.map(drop)
}

async fn attached_program_under_its_own_tmpdir_stops_and_runs_on_once_detached(fixture: &Fixture<'_>, mut start: JsonObject) -> Result<(), TestError> {
    let script = |runtime: &str, flags: &[&str]| -> io::Result<_> {
        let mut command = isolated(runtime, fixture.folder)?;
        command.args(flags).arg(fixture.program);
        Ok(command)
    };
    let mut command = match fixture.language {
        Language::Javascript => script("node", &[]),
        Language::Python => script(str::from_utf8(&ran(Command::new("uv").args(["python", "find"])).await?)?.trim(), &["-X", "frozen_modules=off"]),
        Language::Dotnet => script("dotnet", &[]),
        Language::Native(_) => isolated(fixture.program, fixture.folder),
    }?;
    let mut child = command.arg("--paced").stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
    let input = child.stdin.as_mut().ok_or(Location::caller())?;
    let mut step = async || input.write_all(b"\n").await;
    let mut lines = BufReader::new(child.stdout.take().ok_or(Location::caller())?).lines();
    let mut written = async || time::timeout(WAIT, lines.next_line()).await??.ok_or(TestError::Missing(Location::caller()));
    let first = written().await?;
    let target = match fixture.language {
        Language::Javascript => {
            let inspector = Url::parse(&first)?;
            written().await?;
            ("address".into(), Value::from(inspector.authority()))
        }
        Language::Python | Language::Dotnet | Language::Native(_) => ("pid".into(), Value::from(first.parse::<u32>()?)),
    };

    start.extend([("action".into(), "attach".into()), target]);
    let attached = fixture.call("session", start).await?;
    let session = attached.session()?;
    step().await?;
    let stopped = fixture.call("resume", object!({ "session": session, "action": "wait", "wait_seconds": WAIT.as_secs() })).await?;
    fixture.assert_stop(session, &stopped, "0").await?;

    fixture.call("session", object!({ "session": session, "action": "detach" })).await?;
    step().await?;
    assert_eq!([written().await?, written().await?], ["3", "4"], "a detached program finishes the pass it stopped in and takes the next");
    let status = time::timeout(WAIT, child.wait()).await??;
    assert!(status.success(), "a detached program ends with its input, received {status}");
    Ok(())
}
