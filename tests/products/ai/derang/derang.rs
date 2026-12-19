#![feature(async_fn_track_caller)]

use core::iter;
use core::num::ParseIntError;
use core::panic::{AssertUnwindSafe, Location};
use core::str::Utf8Error;
use core::time::Duration;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::{io, panic};

use backon::{BlockingRetryable as _, ConstantBuilder};
use futures::FutureExt as _;
use futures::future::OptionFuture;
use itertools::Itertools as _;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use rasm_testing::process::isolated;
use rasm_testing::scope::{Scope, scoped};
use rmcp::model::{CallToolRequestParams, ContentBlock, JsonObject};
use rmcp::service::{ClientInitializeError, QuitReason, RunningService, ServiceError};
use rmcp::transport::TokioChildProcess;
use rmcp::{Peer, RoleClient, ServiceExt as _, object};
use rstest::rstest;
use serde_json::Value;
use sysinfo::{Pid, Process, ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::process::Command;
use tokio::{task, time};
use url::Url;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, derive_more::Display)]
#[display(rename_all = "lowercase")]
enum Language {
    Javascript,
    Python,
    Dotnet,
    Cpp,
    Rust,
    Swift,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const WAIT: Duration = Duration::from_mins(1);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(derive_more::Display)]
#[display("{}", self.text().format("\n"))]
struct Answer(Vec<ContentBlock>);

impl Answer {
    fn text(&self) -> impl Iterator<Item = &str> { self.0.iter().filter_map(ContentBlock::as_text).map(|block| block.text.as_str()) }

    fn rows(&self, label: &str) -> impl Iterator<Item = &str> { self.text().flat_map(str::lines).filter_map(move |line| line.strip_prefix(label)?.strip_prefix(": ")) }

    fn values(&self, label: &str) -> impl Iterator<Item = &str> { self.rows(label).map(|row| row.split_once(", ").map_or(row, |(value, _)| value)) }

    #[track_caller]
    fn session(&self) -> Result<&str, TestError> { self.values("session").next().ok_or(TestError::Missing(Location::caller())) }
}

// --- [ERRORS] --------------------------------------------------------------------------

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
        left: NEVec<(Pid, Option<PathBuf>)>,
    },
}

// --- [SERVICES] ------------------------------------------------------------------------

struct Fixture<'run> {
    peer: &'run Peer<RoleClient>,
    language: Language,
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
        let location = format!(", {}", self.location);
        let frame = stop.rows("frame 0").any(|row| row.split(location.as_str()).skip(1).any(|rest| rest.is_empty() || rest.starts_with(", ")));
        assert!(frame, "{}:\n{stop}", self.location);
        let expression = match self.language {
            Language::Rust => "step_index * 10",
            Language::Javascript | Language::Dotnet | Language::Cpp | Language::Swift | Language::Python => "value * 10",
        };
        let evaluated = self.call("evaluate", object!({ "session": session, "expression": expression })).await?;
        assert_eq!(evaluated.values("result").next(), Some(expected), "{expression} at {}:\n{evaluated}", self.location);
        Ok(())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn ran(command: &mut Command) -> Result<Vec<u8>, TestError> {
    let output = command.stdin(Stdio::null()).kill_on_drop(true).output().await?;
    assert!(output.status.success(), "{command:?} exited with {}\n{}\n{}", output.status, String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
    Ok(output.stdout)
}

async fn launched_program_stops_at_its_statement_continues_and_restarts(fixture: &Fixture<'_>, mut start: JsonObject) -> Result<(), TestError> {
    start.extend(object!({ "action": "launch", "program": fixture.program, "cwd": fixture.folder, "wait_seconds": WAIT.as_secs() }));
    let launched = fixture.call("session", start).await?;
    let session = launched.session()?;
    fixture.assert_stop(session, &launched, "0").await?;
    let continued = fixture.call("resume", object!({ "session": session, "action": "continue", "wait_seconds": WAIT.as_secs() })).await?;
    assert!(continued.values("output").contains("3"), "the first pass writing 3:\n{continued}");
    fixture.assert_stop(session, &continued, "10").await?;
    let restarted = fixture.call("session", object!({ "session": session, "action": "restart" })).await?;
    fixture.assert_stop(session, &restarted, "0").await?;
    fixture.call("session", object!({ "session": session, "action": "detach", "ending": "terminate" })).await.map(drop)
}

async fn attached_program_under_its_own_tmpdir_stops_and_runs_on_once_detached(fixture: &Fixture<'_>, mut start: JsonObject) -> Result<(), TestError> {
    let script = |runtime: &str, flags: &[&str]| {
        let mut command = isolated(runtime, fixture.folder);
        command.args(flags).arg(fixture.program);
        command
    };
    let mut command = match fixture.language {
        Language::Javascript => script("node", &[]),
        Language::Python => script(str::from_utf8(&ran(Command::new("uv").args(["python", "find"])).await?)?.trim(), &["-X", "frozen_modules=off"]),
        Language::Dotnet => script("dotnet", &[]),
        Language::Cpp | Language::Rust | Language::Swift => isolated(fixture.program, fixture.folder),
    };
    let mut child = command.arg("--paced").stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
    let input = child.stdin.as_mut().ok_or(Location::caller())?;
    let mut step = async || {
        input.write_u8(b'\n').await?;
        input.flush().await
    };
    let mut lines = BufReader::new(child.stdout.take().ok_or(Location::caller())?).lines();
    let mut written = async || time::timeout(WAIT, lines.next_line()).await??.ok_or(TestError::Missing(Location::caller()));
    let first = written().await?;
    let target = match fixture.language {
        Language::Javascript => {
            let inspector = Url::parse(&first)?;
            written().await?;
            ("address".into(), Value::from(inspector.authority()))
        }
        Language::Python | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift => ("pid".into(), Value::from(first.parse::<u32>()?)),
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

// --- [COMPOSITION] ---------------------------------------------------------------------

#[rstest]
#[case::javascript(Language::Javascript, "app.ts", "const following = value + names.length;")]
#[case::python(Language::Python, "app.py", "following = value + len(names)")]
#[case::dotnet(Language::Dotnet, "Program.cs", "int following = value + names.Length;")]
#[case::cpp(Language::Cpp, "main.cpp", "// @breakpoint")]
#[case::rust(Language::Rust, "main.rs", "let following = step_index + names.len();")]
#[case::swift(Language::Swift, "main.swift", "// @breakpoint")]
#[tokio::test(flavor = "multi_thread")]
async fn statement_breakpoint(
    #[case] language: Language,
    #[case] filename: &str,
    #[case] marker: &'static str,
    #[values(launched_program_stops_at_its_statement_continues_and_restarts, attached_program_under_its_own_tmpdir_stops_and_runs_on_once_detached)] run: impl AsyncFnOnce(
        &Fixture<'_>,
        JsonObject,
    )
        -> Result<(), TestError>,
) -> Result<(), Scope> {
    const ENDING: ConstantBuilder = ConstantBuilder::new().with_delay(Duration::from_millis(250)).with_max_times(80);
    let drained = move |folder: PathBuf| {
        let mut system = System::new()?;
        let ended = || {
            system.refresh_processes_specifics(ProcessesToUpdate::All, true, ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always));
            let inside = system.processes().iter().filter_map(|(&pid, process)| process.cwd().filter(|cwd| cwd.starts_with(&folder)).map(|_| pid));
            NEVec::try_from_vec(inside.collect()).map_or(Ok(()), Err)
        };
        ended.retry(ENDING).call().map_err(|pids| {
            system.refresh_processes_specifics(ProcessesToUpdate::Some(pids.as_ref()), true, ProcessRefreshKind::nothing().with_exe(UpdateKind::Always));
            let left = pids.into_nonempty_iter().map(|pid| (pid, system.process(pid).and_then(Process::exe).map(Path::to_owned))).collect();
            TestError::Leftover { language, left }
        })
    };
    scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |held: &Path| -> Result<(), TestError> {
        let folder = fs_err::tokio::canonicalize(held).await?;
        let name = language.to_string();
        let file = Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures").join(&name).join(filename);
        let source = fs_err::tokio::read_to_string(&file).await?;
        let locations = iter::zip(1_usize.., source.lines().map(str::trim)).filter(|(_, line)| line.ends_with(marker));
        let (line, statement) = locations.exactly_one().map_err(|matches| TestError::Statement { file: file.clone(), marker, matches: matches.count() })?;
        let location = format!("{}:{line}", file.display());
        let start = object!({ "language": name, "breakpoints": [{ "file": file, "statement": statement }] });
        let compile = async |compiler: &str, flags: &[&str]| {
            let program = folder.join("program");
            ran(Command::new(compiler).args(flags).arg(&file).arg("-o").arg(&program)).await?;
            Ok::<_, TestError>(program)
        };
        let program = match language {
            Language::Javascript | Language::Python => file,
            Language::Dotnet => {
                let path = ran(Command::new("dotnet").arg("msbuild").arg(file.with_file_name("Derang.Fixture.csproj")).arg("-getProperty:TargetPath")).await?;
                PathBuf::from(str::from_utf8(&path)?.trim())
            }
            Language::Cpp => compile("clang++", &["-std=c++2c", "-g", "-O0"]).await?,
            Language::Rust => PathBuf::from(env!("CARGO_BIN_EXE_derang-fixture")),
            Language::Swift => compile("xcrun", &["swiftc", "-g", "-Onone"]).await?,
        };
        let mut client = None;
        let outcome = AssertUnwindSafe(async {
            let transport = TokioChildProcess::new(isolated(env!("CARGO_BIN_FILE_DERANG"), &folder))?;
            let peer = client.insert(().serve(transport).await.map_err(Box::new)?).peer();
            run(&Fixture { peer, language, folder: &folder, program: &program, location }, start).await
        })
        .catch_unwind()
        .await;
        let shutdown = OptionFuture::from(client.map(RunningService::cancel)).await.transpose();
        let remaining = task::spawn_blocking(move || drained(folder)).await;
        outcome.unwrap_or_else(|panicked| panic::resume_unwind(panicked))?;
        match shutdown? {
            Some(QuitReason::JoinError(error)) => Err(error.into()),
            _ => remaining?,
        }
    })
    .await
}
