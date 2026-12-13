use core::num::ParseIntError;
use core::time::Duration;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::string::FromUtf8Error;
use std::{io, thread};

use backon::{BlockingRetryable as _, ConstantBuilder};
use nonempty_collections::NEVec;
use rasm_testing::{Scope, scoped as scoped_folder};
use rmcp::model::{CallToolRequestParams, object};
use rmcp::service::{ClientInitializeError, RunningService, ServiceError};
use rmcp::transport::TokioChildProcess;
use rmcp::{RoleClient, ServiceExt as _};
use rstest::rstest;
use serde_json::{Map, Value, json};
use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::time;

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

// --- [MODELS] --------------------------------------------------------------------------

struct Answer(String);

impl Answer {
    fn facts(&self, label: &str) -> Vec<&str> { self.0.lines().filter_map(|line| line.split_once(": ")).filter(|(head, _)| *head == label).flat_map(|(_, value)| value.split(", ")).collect() }
}

struct Fixture {
    language: Language,
    file: PathBuf,
    statement: String,
    line: usize,
    program: PathBuf,
    launcher: Vec<String>,
}

impl Fixture {
    async fn built(language: Language, folder: &Path) -> Result<Self, TestError> {
        async fn ran(command: &mut Command) -> Result<String, TestError> {
            let output = command.stdin(Stdio::null()).output().await?;
            assert!(output.status.success(), "{command:?}: {}", String::from_utf8_lossy(&output.stderr));
            Ok(String::from_utf8(output.stdout)?.trim().to_owned())
        }
        let (path, marker) = match language {
            Language::Javascript => ("javascript/app.ts", "const following = value + names.length;"),
            Language::Python => ("python/app.py", "following = value + len(names)"),
            Language::Dotnet => ("dotnet/Program.cs", "int following = value + names.Length;"),
            Language::Cpp => ("cpp/main.cpp", "std::cout << following << std::endl;"),
            Language::Rust => ("rust/main.rs", "let following = value + names.len();"),
            Language::Swift => ("swift/main.swift", "// @breakpoint"),
        };
        let file = Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures").join(path);
        let source = fs_err::tokio::read_to_string(&file).await?;
        let mut locations = source.lines().map(str::trim).enumerate().filter(|(_, line)| line.ends_with(marker));
        let (index, statement) = locations.next().filter(|_| locations.next().is_none()).ok_or_else(|| TestError::Statement { file: file.clone(), marker })?;
        let compiled = folder.join("program");
        let (program, launcher) = match language {
            Language::Javascript => (file.clone(), vec!["node".to_owned()]),
            Language::Python => (file.clone(), vec![ran(Command::new("uv").args(["python", "find"])).await?, "-X".to_owned(), "frozen_modules=off".to_owned()]),
            Language::Dotnet => {
                let project = file.with_file_name("Derang.Fixture.csproj");
                (PathBuf::from(ran(Command::new("dotnet").arg("msbuild").arg(project).arg("-getProperty:TargetPath")).await?), vec!["dotnet".to_owned()])
            }
            Language::Cpp => {
                drop(ran(Command::new("clang++").args(["-std=c++2c", "-g", "-O0"]).arg(&file).arg("-o").arg(&compiled)).await?);
                (compiled, Vec::new())
            }
            Language::Rust => (PathBuf::from(env!("CARGO_BIN_EXE_derang-fixture")), Vec::new()),
            Language::Swift => {
                drop(ran(Command::new("xcrun").args(["swiftc", "-g", "-Onone"]).arg(&file).arg("-o").arg(&compiled)).await?);
                (compiled, Vec::new())
            }
        };
        Ok(Self { language, file, statement: statement.to_owned(), line: index.strict_add(1), program, launcher })
    }

    fn session(&self, action: &str, target: Value) -> Value {
        let target = match target {
            Value::Object(fields) => fields,
            _ => Map::new(),
        };
        Value::Object(
            target
                .into_iter()
                .chain([("action".into(), json!(action)), ("language".into(), json!(self.language.to_string())), ("breakpoints".into(), json!([{ "file": self.file, "statement": self.statement }]))])
                .collect(),
        )
    }

    fn location(&self) -> String { format!("{}:{}", self.file.display(), self.line) }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum TestError {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Utf8(#[from] FromUtf8Error),
    #[error(transparent)]
    Initialize(#[from] Box<ClientInitializeError>),
    #[error(transparent)]
    Service(#[from] ServiceError),
    #[error(transparent)]
    Join(#[from] tokio::task::JoinError),
    #[error(transparent)]
    Elapsed(#[from] time::error::Elapsed),
    #[error(transparent)]
    ParsePid(#[from] ParseIntError),
    #[error(transparent)]
    Sysinfo(#[from] sysinfo::Error),
    #[error("breakpoint marker {marker} must identify one line in {}", file.display())]
    Statement { file: PathBuf, marker: &'static str },
    #[error("evaluate result absent")]
    EvaluateResult,
    #[error("child stdin absent")]
    ChildStdin,
    #[error("child stdout absent")]
    ChildStdout,
    #[error("inspector address absent")]
    InspectorAddress,
    #[error("paced output line absent")]
    PacedOutput,
    #[error("session id absent")]
    SessionId,
    #[error("{language}: closed server left processes: {left:?}")]
    Leftover { language: Language, left: NEVec<(Pid, Option<PathBuf>)> },
}

// --- [SERVICES] ------------------------------------------------------------------------

struct Agent(RunningService<RoleClient, ()>);

impl Agent {
    async fn started(folder: &Path) -> Result<Self, TestError> {
        let mut server = Command::new(env!("CARGO_BIN_FILE_DERANG"));
        server.current_dir(folder);
        ().serve(TokioChildProcess::new(server)?).await.map(Self).map_err(|error| TestError::Initialize(Box::new(error)))
    }

    async fn call(&self, tool: &'static str, arguments: Value) -> Result<Answer, TestError> {
        let answered = self.0.peer().call_tool(CallToolRequestParams::new(tool).with_arguments(object(arguments))).await?;
        let text = Vec::from_iter(answered.content.iter().filter_map(|block| block.as_text()).map(|block| block.text.as_str())).join("\n");
        assert_ne!(answered.is_error, Some(true), "{tool}: {text}");
        Ok(Answer(text))
    }

    async fn evaluated(&self, session: &str) -> Result<String, TestError> {
        let answer = self.call("evaluate", json!({ "session": session, "expression": "value * 10" })).await?;
        answer.facts("result").first().copied().map(str::to_owned).ok_or(TestError::EvaluateResult)
    }
}

struct Paced {
    child: Child,
    stdin: ChildStdin,
    lines: Lines<BufReader<ChildStdout>>,
    target: Value,
}

impl Paced {
    async fn started(fixture: &Fixture, folder: &Path) -> Result<Self, TestError> {
        let argv = Vec::from_iter(fixture.launcher.iter().map(AsRef::as_ref).chain([fixture.program.as_os_str(), "--paced".as_ref()]));
        let mut command = Command::new(argv[0]);
        command.args(&argv[1..]).env("TMPDIR", folder).current_dir(folder).stdin(Stdio::piped()).stdout(Stdio::piped()).kill_on_drop(true);
        let mut child = command.spawn()?;
        let stdin = child.stdin.take().ok_or(TestError::ChildStdin)?;
        let mut lines = BufReader::new(child.stdout.take().ok_or(TestError::ChildStdout)?).lines();
        let inspector = match fixture.language {
            Language::Javascript => Some(written(&mut lines).await?),
            Language::Python | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift => None,
        };
        let pid = written(&mut lines).await?;
        let target = match inspector {
            None => json!({ "pid": pid.parse::<u32>()? }),
            Some(url) => {
                json!({ "address": url.split('/').nth(2).ok_or(TestError::InspectorAddress)? })
            }
        };
        Ok(Self { child, stdin, lines, target })
    }

    async fn step(&mut self) -> Result<(), TestError> {
        self.stdin.write_all(b"\n").await?;
        self.stdin.flush().await?;
        Ok(())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn written(lines: &mut Lines<BufReader<ChildStdout>>) -> Result<String, TestError> { time::timeout(Duration::from_mins(1), lines.next_line()).await??.ok_or(TestError::PacedOutput) }

async fn scoped(language: Language, test: impl AsyncFnOnce(&Path, &Fixture) -> Result<(), TestError>) -> Result<(), Scope> {
    const ENDING: ConstantBuilder = ConstantBuilder::new().with_delay(Duration::from_millis(250)).with_max_times(80);
    scoped_folder(Path::new(env!("CARGO_TARGET_TMPDIR")), async |held: &Path| -> Result<(), TestError> {
        let folder = fs_err::tokio::canonicalize(held).await?;
        let fixture = Fixture::built(language, &folder).await?;
        test(&folder, &fixture).await?;
        let mut system = System::new()?;
        let ended = || {
            system.refresh_processes_specifics(ProcessesToUpdate::All, true, ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always).with_exe(UpdateKind::Always));
            let inside = system.processes().values().filter(|process| process.cwd().is_some_and(|cwd| cwd.starts_with(&folder)));
            NEVec::try_from_vec(inside.map(|process| (process.pid(), process.exe().map(Path::to_owned))).collect()).map_or(Ok(()), |left| Err(TestError::Leftover { language, left }))
        };
        ended.retry(ENDING).sleep(thread::sleep).call()
    })
    .await
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[rstest]
#[case::javascript(Language::Javascript)]
#[case::python(Language::Python)]
#[case::dotnet(Language::Dotnet)]
#[case::cpp(Language::Cpp)]
#[case::rust(Language::Rust)]
#[case::swift(Language::Swift)]
#[tokio::test(flavor = "multi_thread")]
async fn launched_program_stops_at_its_statement_continues_and_restarts(#[case] language: Language) -> Result<(), Scope> {
    scoped(language, async |folder, fixture| {
        let (agent, location) = (Agent::started(folder).await?, fixture.location());
        let launched = agent.call("session", fixture.session("launch", json!({ "program": fixture.program, "cwd": folder, "wait_seconds": 60 }))).await?;
        let session = launched.facts("session").first().copied().map(str::to_owned).ok_or(TestError::SessionId)?;
        let stopped = |answer: &Answer| answer.facts("frame 0").contains(&location.as_str());
        assert!(stopped(&launched), "{location}:\n{}", launched.0);
        assert_eq!(agent.evaluated(&session).await?, "0", "the first pass counts from 0");
        let continued = agent.call("resume", json!({ "session": session, "action": "continue", "wait_seconds": 60 })).await?;
        assert!(stopped(&continued) && continued.facts("output").contains(&"3"), "{location}, the first pass writing 3:\n{}", continued.0);
        assert_eq!(agent.evaluated(&session).await?, "10", "the second pass counts 1");
        let restarted = agent.call("session", json!({ "session": session, "action": "restart" })).await?;
        assert!(stopped(&restarted), "{location} of a new run under the same id:\n{}", restarted.0);
        assert_eq!(agent.evaluated(&session).await?, "0", "a restarted program counts from 0");
        drop(agent.call("session", json!({ "session": session, "action": "detach", "ending": "terminate" })).await?);
        drop(agent.0.cancel().await?);
        Ok(())
    })
    .await
}

#[rstest]
#[case::javascript(Language::Javascript)]
#[case::python(Language::Python)]
#[case::dotnet(Language::Dotnet)]
#[case::cpp(Language::Cpp)]
#[case::rust(Language::Rust)]
#[case::swift(Language::Swift)]
#[tokio::test(flavor = "multi_thread")]
async fn attached_program_under_its_own_tmpdir_stops_and_runs_on_once_detached(#[case] language: Language) -> Result<(), Scope> {
    scoped(language, async |folder, fixture| {
        let (agent, location, mut paced) = (Agent::started(folder).await?, fixture.location(), Paced::started(fixture, folder).await?);
        let attached = agent.call("session", fixture.session("attach", paced.target.clone())).await?;
        let session = attached.facts("session").first().copied().map(str::to_owned).ok_or(TestError::SessionId)?;
        paced.step().await?;
        let stopped = agent.call("resume", json!({ "session": session, "action": "wait", "wait_seconds": 60 })).await?;
        assert!(stopped.facts("frame 0").contains(&location.as_str()), "{location}:\n{}", stopped.0);
        assert_eq!(agent.evaluated(&session).await?, "0", "the first pass counts from 0");
        drop(agent.call("session", json!({ "session": session, "action": "detach" })).await?);
        paced.step().await?;
        let lines = [written(&mut paced.lines).await?, written(&mut paced.lines).await?];
        assert_eq!(lines, ["3", "4"], "a detached program finishes the pass it stopped in and takes the next");
        drop(paced.stdin);
        assert!(paced.child.wait().await?.success(), "a detached program ends with its input");
        drop(agent.0.cancel().await?);
        Ok(())
    })
    .await
}
