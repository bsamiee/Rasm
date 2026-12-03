use core::time::Duration;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::thread;

use backon::{BlockingRetryable as _, ConstantBuilder};
use claims::{assert_ok, assert_some};
use nonempty_collections::NEVec;
use rasm_testing::{Failure, Folder};
use rmcp::model::{CallToolRequestParams, object};
use rmcp::service::RunningService;
use rmcp::transport::TokioChildProcess;
use rmcp::{RoleClient, ServiceExt as _};
use rstest::rstest;
use serde_json::{Value, json};
use sysinfo::{ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::time;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, strum::Display)]
#[strum(serialize_all = "lowercase")]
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
    statement: &'static str,
    program: PathBuf,
    launcher: Vec<String>,
}

impl Fixture {
    async fn built(language: Language, folder: &Path) -> Self {
        async fn ran(command: &mut Command) -> String {
            let output = assert_ok!(command.stdin(Stdio::null()).output().await);
            assert!(output.status.success(), "{command:?}: {}", String::from_utf8_lossy(&output.stderr));
            assert_ok!(String::from_utf8(output.stdout)).trim().to_owned()
        }
        let (path, statement) = match language {
            Language::Javascript => ("javascript/app.ts", "const following = value + names.length;"),
            Language::Python => ("python/app.py", "following = value + len(names)"),
            Language::Dotnet => ("dotnet/Program.cs", "int following = value + names.Length;"),
            Language::Cpp => ("cpp/main.cpp", "std::cout << following << std::endl;"),
            Language::Rust => ("rust/main.rs", "let following = value + names.len();"),
            Language::Swift => ("swift/main.swift", "let following = value + names.count"),
        };
        let file = Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures").join(path);
        let compiled = folder.join("program");
        let (program, launcher) = match language {
            Language::Javascript => (file.clone(), vec!["node".to_owned()]),
            Language::Python => (file.clone(), vec![ran(Command::new("uv").args(["python", "find"])).await]),
            Language::Dotnet => {
                let project = file.with_file_name("Derang.Fixture.csproj");
                let built = ran(Command::new("dotnet").arg("build").arg(project).args(["-getProperty:TargetPath", "-target:Build"])).await;
                (PathBuf::from(built), vec!["dotnet".to_owned()])
            }
            Language::Cpp => {
                ran(Command::new("clang++").args(["-std=c++2c", "-g", "-O0"]).arg(&file).arg("-o").arg(&compiled)).await;
                (compiled, Vec::new())
            }
            Language::Rust => (PathBuf::from(env!("CARGO_BIN_EXE_derang-fixture")), Vec::new()),
            Language::Swift => {
                ran(Command::new("xcrun").args(["swiftc", "-g", "-Onone"]).arg(&file).arg("-o").arg(&compiled)).await;
                (compiled, Vec::new())
            }
        };
        Self { language, file, statement, program, launcher }
    }

    fn session(&self, action: &str, mut target: Value) -> Value {
        target["action"] = json!(action);
        target["language"] = json!(self.language.to_string());
        target["breakpoints"] = json!([{ "file": self.file, "statement": self.statement }]);
        target
    }

    async fn location(&self) -> String {
        let text = assert_ok!(fs_err::tokio::read_to_string(&self.file).await);
        let index = assert_some!(text.lines().position(|line| line.trim() == self.statement));
        format!("{}:{}", self.file.display(), index + 1)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct Agent(RunningService<RoleClient, ()>);

impl Agent {
    async fn started(folder: &Path) -> Self {
        let mut server = Command::new(env!("CARGO_BIN_FILE_DERANG"));
        server.current_dir(folder);
        Self(assert_ok!(().serve(assert_ok!(TokioChildProcess::new(server))).await))
    }

    async fn call(&self, tool: &'static str, arguments: Value) -> Answer {
        let answered = assert_ok!(self.0.peer().call_tool(CallToolRequestParams::new(tool).with_arguments(object(arguments))).await);
        let text = Vec::from_iter(answered.content.iter().filter_map(|block| block.as_text()).map(|block| block.text.as_str())).join("\n");
        assert_ne!(answered.is_error, Some(true), "{tool}: {text}");
        Answer(text)
    }

    async fn evaluated(&self, session: &str) -> String {
        let answer = self.call("evaluate", json!({ "session": session, "expression": "value * 10" })).await;
        assert_some!(answer.facts("result").first().copied().map(str::to_owned), "{}", answer.0)
    }
}

struct Paced {
    child: Child,
    stdin: ChildStdin,
    lines: Lines<BufReader<ChildStdout>>,
    target: Value,
}

impl Paced {
    async fn started(fixture: &Fixture, folder: &Path) -> Self {
        let argv = Vec::from_iter(fixture.launcher.iter().map(AsRef::as_ref).chain([fixture.program.as_os_str(), "--paced".as_ref()]));
        let mut command = Command::new(argv[0]);
        command.args(&argv[1..]).env("TMPDIR", folder).current_dir(folder).stdin(Stdio::piped()).stdout(Stdio::piped()).kill_on_drop(true);
        let mut child = assert_ok!(command.spawn());
        let stdin = assert_some!(child.stdin.take());
        let mut lines = BufReader::new(assert_some!(child.stdout.take())).lines();
        let inspector = match fixture.language {
            Language::Javascript => Some(written(&mut lines).await),
            Language::Python | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift => None,
        };
        let pid = written(&mut lines).await;
        let target = inspector.map_or_else(|| json!({ "pid": assert_ok!(pid.parse::<u32>()) }), |url| json!({ "address": assert_some!(url.split('/').nth(2)) }));
        Self { child, stdin, lines, target }
    }

    async fn step(&mut self) {
        assert_ok!(self.stdin.write_all(b"\n").await);
        assert_ok!(self.stdin.flush().await);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn written(lines: &mut Lines<BufReader<ChildStdout>>) -> String { assert_some!(assert_ok!(assert_ok!(time::timeout(Duration::from_mins(1), lines.next_line()).await))) }

async fn scoped(language: Language, test: impl AsyncFnOnce(&Path, &Fixture)) -> Result<(), Failure> {
    const ENDING: ConstantBuilder = ConstantBuilder::new().with_delay(Duration::from_millis(250)).with_max_times(80);
    Folder::scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |held: &Folder| {
        let folder = assert_ok!(fs_err::tokio::canonicalize(held.path()).await);
        let fixture = Fixture::built(language, &folder).await;
        test(&folder, &fixture).await;
        let mut system = assert_ok!(System::new());
        let ended = || {
            system.refresh_processes_specifics(ProcessesToUpdate::All, true, ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always).with_exe(UpdateKind::Always));
            let inside = system.processes().values().filter(|process| process.cwd().is_some_and(|cwd| cwd.starts_with(&folder)));
            NEVec::try_from_vec(inside.map(|process| (process.pid(), process.exe().map(Path::to_owned))).collect()).map_or(Ok(()), Err)
        };
        assert_ok!(ended.retry(ENDING).sleep(thread::sleep).call(), "{language}: a closed server leaves no process of its sessions");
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
async fn launched_program_stops_at_its_statement_continues_and_restarts(#[case] language: Language) -> Result<(), Failure> {
    scoped(language, async |folder, fixture| {
        let (agent, location) = (Agent::started(folder).await, fixture.location().await);
        let launched = agent.call("session", fixture.session("launch", json!({ "program": fixture.program, "cwd": folder, "wait_seconds": 60 }))).await;
        let session = assert_some!(launched.facts("session").first().copied().map(str::to_owned));
        let stopped = |answer: &Answer| answer.facts("frame 0").contains(&location.as_str());
        assert!(stopped(&launched), "{location}:\n{}", launched.0);
        assert_eq!(agent.evaluated(&session).await, "0", "the first pass counts from 0");
        let continued = agent.call("resume", json!({ "session": session, "action": "continue", "wait_seconds": 60 })).await;
        assert!(stopped(&continued) && continued.facts("output").contains(&"3"), "{location}, the first pass writing 3:\n{}", continued.0);
        assert_eq!(agent.evaluated(&session).await, "10", "the second pass counts 1");
        let restarted = agent.call("session", json!({ "session": session, "action": "restart" })).await;
        assert!(stopped(&restarted), "{location} of a new run under the same id:\n{}", restarted.0);
        assert_eq!(agent.evaluated(&session).await, "0", "a restarted program counts from 0");
        agent.call("session", json!({ "session": session, "action": "detach", "terminate": true })).await;
        assert_ok!(agent.0.cancel().await);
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
async fn attached_program_under_its_own_tmpdir_stops_and_runs_on_once_detached(#[case] language: Language) -> Result<(), Failure> {
    scoped(language, async |folder, fixture| {
        let (agent, location, mut paced) = (Agent::started(folder).await, fixture.location().await, Paced::started(fixture, folder).await);
        let attached = agent.call("session", fixture.session("attach", paced.target.clone())).await;
        let session = assert_some!(attached.facts("session").first().copied().map(str::to_owned));
        paced.step().await;
        let stopped = agent.call("resume", json!({ "session": session, "action": "wait", "wait_seconds": 60 })).await;
        assert!(stopped.facts("frame 0").contains(&location.as_str()), "{location}:\n{}", stopped.0);
        assert_eq!(agent.evaluated(&session).await, "0", "the first pass counts from 0");
        agent.call("session", json!({ "session": session, "action": "detach" })).await;
        paced.step().await;
        let lines = [written(&mut paced.lines).await, written(&mut paced.lines).await];
        assert_eq!(lines, ["3", "4"], "a detached program finishes the pass it stopped in and takes the next");
        drop(paced.stdin);
        assert!(assert_ok!(paced.child.wait().await).success(), "a detached program ends with its input");
        assert_ok!(agent.0.cancel().await);
    })
    .await
}
