use core::iter;
use core::net::SocketAddr;
use core::num::ParseIntError;
use core::str::FromStr;
use core::time::Duration;
use std::collections::BTreeMap;
use std::ffi::{OsStr, OsString};
use std::io;
use std::path::{Path, PathBuf};
use std::process::{ExitStatus, Stdio};

use camino::{Utf8Path, Utf8PathBuf};
use rmcp::model::{CallToolRequestParams, CallToolResult, JsonObject};
use rmcp::service::{ClientInitializeError, RunningService, ServiceError};
use rmcp::transport::TokioChildProcess;
use rmcp::{RoleClient, ServiceExt as _};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use sysinfo::{ProcessRefreshKind, ProcessesToUpdate, Signal, System, UpdateKind};
use tempfile::TempDir;
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::time::error::Elapsed;
use tokio::{task, time};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, strum::IntoStaticStr, strum::Display)]
#[serde(into = "&'static str")]
#[strum(serialize_all = "lowercase")]
pub enum Language {
    Javascript,
    Python,
    Dotnet,
    Cpp,
    Rust,
    Swift,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Target {
    Pid(u32),
    Address(SocketAddr),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Of {
    Frames,
    Scopes,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Action {
    Wait,
    Continue,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROW: &str = "derang";
const PRINTED: Duration = Duration::from_secs(30);
const STOPPED: u64 = 60;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Built {
    pub derang: &'static str,
    pub rust: &'static str,
}

#[derive(Debug, Deserialize)]
struct Plugin {
    #[serde(rename = "mcpServers")]
    servers: BTreeMap<String, Row>,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
enum Row {
    Stdio {
        command: String,
        #[serde(default)]
        args: Vec<String>,
    },
    Http,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "PascalCase")]
struct Reported {
    target_results: Results,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "PascalCase")]
struct Results {
    build: Outputs,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "PascalCase")]
struct Outputs {
    items: Vec<Item>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "PascalCase")]
struct Item {
    identity: PathBuf,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Breakpoint {
    file: PathBuf,
    statement: &'static str,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Fixture {
    language: Language,
    breakpoint: Breakpoint,
}

impl Fixture {
    #[must_use]
    pub fn of(language: Language) -> Self {
        let (file, statement) = match language {
            Language::Javascript => ("javascript/app.ts", "const following = value + names.length;"),
            Language::Python => ("python/app.py", "following = value + len(names)"),
            Language::Dotnet => ("dotnet/Program.cs", "int following = value + names.Length;"),
            Language::Cpp => ("cpp/main.cpp", "std::cout << following << std::endl;"),
            Language::Rust => ("rust/main.rs", "let following = value + names.len();"),
            Language::Swift => ("swift/main.swift", "let following = value + names.count"),
        };
        Self { language, breakpoint: Breakpoint { file: Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures").join(file), statement } }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Program {
    path: PathBuf,
    launcher: Vec<OsString>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "action", rename_all = "lowercase")]
pub enum Lifecycle {
    List,
    Launch {
        language: Language,
        program: PathBuf,
        #[serde(skip_serializing_if = "Vec::is_empty")]
        args: Vec<&'static str>,
        cwd: Utf8PathBuf,
        breakpoints: Vec<Breakpoint>,
        wait_seconds: u64,
    },
    Attach {
        language: Language,
        #[serde(flatten)]
        target: Target,
        breakpoints: Vec<Breakpoint>,
        wait_seconds: u64,
    },
    Restart,
    Detach {
        terminate: bool,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, strum::IntoStaticStr)]
#[serde(untagged)]
#[strum(serialize_all = "lowercase")]
pub enum Request {
    Session(Lifecycle),
    Read {
        of: Of,
        #[serde(skip_serializing_if = "Option::is_none")]
        start: Option<u64>,
    },
    Evaluate {
        expression: &'static str,
    },
    Resume {
        action: Action,
        wait_seconds: u64,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Call {
    #[serde(skip_serializing_if = "Option::is_none")]
    session: Option<String>,
    #[serde(flatten)]
    request: Request,
}

impl Call {
    #[must_use]
    pub fn launch(fixture: &Fixture, program: &Program, folder: &Utf8Path, args: Vec<&'static str>) -> Self {
        let Fixture { language, breakpoint } = fixture.clone();
        Self::from(Request::Session(Lifecycle::Launch { language, program: program.path.clone(), args, cwd: folder.to_owned(), breakpoints: vec![breakpoint], wait_seconds: STOPPED }))
    }

    #[must_use]
    pub fn attach(fixture: &Fixture, target: Target) -> Self {
        let Fixture { language, breakpoint } = fixture.clone();
        Self::from(Request::Session(Lifecycle::Attach { language, target, breakpoints: vec![breakpoint], wait_seconds: 0 }))
    }

    #[must_use]
    pub fn detach(terminate: bool) -> Self { Self::from(Request::Session(Lifecycle::Detach { terminate })) }

    #[must_use]
    pub fn session(lifecycle: Lifecycle) -> Self { Self::from(Request::Session(lifecycle)) }

    #[must_use]
    pub fn read() -> Self { Self::from(Request::Read { of: Of::Scopes, start: None }) }

    #[must_use]
    pub fn frames(start: u64) -> Self { Self::from(Request::Read { of: Of::Frames, start: Some(start) }) }

    #[must_use]
    pub fn evaluate(expression: &'static str) -> Self { Self::from(Request::Evaluate { expression }) }

    #[must_use]
    pub fn resume(action: Action) -> Self { Self::from(Request::Resume { action, wait_seconds: STOPPED }) }

    #[must_use]
    pub fn named(self, session: impl Into<String>) -> Self { Self { session: Some(session.into()), ..self } }
}

impl From<Request> for Call {
    fn from(value: Request) -> Self { Self { session: None, request: value } }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Exchange {
    connection: &'static str,
    tool: &'static str,
    arguments: Call,
    failed: bool,
    answer: Vec<String>,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum HarnessError {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error("row {ROW} of the tool plugin is unreadable")]
    Plugin { source: serde_path_to_error::Error<serde_json::Error> },
    #[error("row {ROW} is absent from the tool plugin")]
    Absent,
    #[error("{} is outside a git repository", folder)]
    Unrooted { folder: Utf8PathBuf },
    #[error("{} is no UTF-8 path", path.display())]
    Unnamed { path: PathBuf },
    #[error("{}: {status}, {stderr}", program.display())]
    Failed { program: PathBuf, status: ExitStatus, stderr: String },
    #[error("build report is unreadable: {reported}")]
    Reported { reported: String, source: serde_path_to_error::Error<serde_json::Error> },
    #[error("build reported no output")]
    Unbuilt,
    #[error("arguments of {tool} do not encode")]
    Encoded { tool: &'static str, source: serde_json::Error },
    #[error("arguments of {tool} are no JSON object")]
    Arguments { tool: &'static str, source: serde_path_to_error::Error<serde_json::Error> },
    #[error("connection {connection} did not open")]
    Connected { connection: &'static str, source: Box<ClientInitializeError> },
    #[error("connection {connection} opened no session")]
    Unopened { connection: &'static str },
    #[error("{tool} call of connection {connection} went unanswered")]
    Called { connection: &'static str, tool: &'static str, source: Box<ServiceError> },
    #[error("{} closed its output", program.display())]
    Ended { program: PathBuf },
    #[error("{} wrote no line in {} s", program.display(), waited.as_secs())]
    Silent { program: PathBuf, waited: Duration, source: Elapsed },
    #[error("{} ended {status} once its input closed", program.display())]
    Exited { program: PathBuf, status: ExitStatus },
    #[error("{} wrote {line}, no number", program.display())]
    Number { program: PathBuf, line: String, source: ParseIntError },
    #[error("{} wrote {line}, no inspector address", program.display())]
    Inspector { program: PathBuf, line: String, source: url::ParseError },
}

// --- [SERVICES] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct Scene {
    root: Utf8PathBuf,
    repository: Utf8PathBuf,
    temporary: Utf8PathBuf,
    built: Built,
    held: TempDir,
}

impl Scene {
    pub fn new(root: &Path, built: Built) -> Result<Self, HarnessError> {
        let named = |path: PathBuf| Utf8PathBuf::from_path_buf(path).map_err(|path| HarnessError::Unnamed { path });
        let root = named(fs_err::canonicalize(root)?)?;
        let marked = root.ancestors().map(|folder| fs_err::exists(folder.join(".git")).map(|marked| marked.then_some(folder))).find_map(Result::transpose).transpose()?;
        let repository = marked.ok_or_else(|| HarnessError::Unrooted { folder: root.clone() })?.to_owned();
        let held = tempfile::Builder::new().prefix("derang").tempdir_in("/tmp")?;
        Ok(Self { root, repository, temporary: named(held.path().to_owned())?, built, held })
    }

    #[must_use]
    pub fn folder(&self) -> &Utf8Path { &self.root }

    pub async fn connect(&self, connection: &'static str) -> Result<Conversation, HarnessError> {
        const PLUGIN: &str = include_str!("../../../../plugins/shared/tool/.mcp.json");
        let Plugin { mut servers } = decoded(PLUGIN).map_err(|source| HarnessError::Plugin { source })?;
        let Some(Row::Stdio { command, args }) = servers.remove(ROW) else { return Err(HarnessError::Absent) };
        let resolved = Path::new(self.built.derang).file_name().filter(|name| *name == command.as_str()).map_or_else(|| PathBuf::from(&command), |_| PathBuf::from(self.built.derang));
        let mut server = Command::new(resolved);
        server.args(args).current_dir(&self.root);
        let stderr = fs_err::tokio::File::create(self.root.join(format!("{connection}.stderr"))).await?.into_std().await.into_file();
        let (transport, _) = TokioChildProcess::builder(server).stderr(Stdio::from(stderr)).spawn()?;
        let running = ().serve(transport).await.map_err(|source| HarnessError::Connected { connection, source: Box::new(source) })?;
        Ok(Conversation { connection, running, session: None })
    }

    pub async fn prepare(&self, fixture: &Fixture) -> Result<Program, HarnessError> {
        async fn ran(command: &mut Command) -> Result<String, HarnessError> {
            let output = command.stdin(Stdio::null()).kill_on_drop(true).output().await?;
            let text = |bytes: &[u8]| String::from_utf8_lossy(bytes).trim().to_owned();
            if output.status.success() {
                Ok(text(&output.stdout))
            } else {
                Err(HarnessError::Failed { program: PathBuf::from(command.as_std().get_program()), status: output.status, stderr: text(&output.stderr) })
            }
        }
        let (file, folder) = (&fixture.breakpoint.file, fixture.breakpoint.file.parent().unwrap_or(&fixture.breakpoint.file));
        let compiled = self.root.join(fixture.language.to_string()).into_std_path_buf();
        let program = |path: PathBuf, launcher: Vec<OsString>| Program { path, launcher };
        match fixture.language {
            Language::Javascript => Ok(program(file.clone(), vec!["node".into()])),
            Language::Python => Ok(program(file.clone(), vec![ran(Command::new("uv").args(["python", "find"]).current_dir(folder)).await?.into()])),
            Language::Rust => Ok(program(PathBuf::from(self.built.rust), Vec::new())),
            Language::Dotnet => {
                let reported = ran(Command::new("dotnet").arg("build").arg(folder.join("Derang.Fixture.csproj")).arg("-getTargetResult:Build")).await?;
                let Reported { target_results: Results { build: Outputs { items } } } = decoded(&reported).map_err(|source| HarnessError::Reported { reported: reported.clone(), source })?;
                let Item { identity } = items.into_iter().next().ok_or(HarnessError::Unbuilt)?;
                Ok(program(identity, vec!["dotnet".into()]))
            }
            Language::Cpp => {
                ran(Command::new("clang++").args(["-std=c++2c", "-g", "-O0"]).arg(file).arg("-o").arg(&compiled)).await?;
                Ok(program(compiled, Vec::new()))
            }
            Language::Swift => {
                ran(Command::new("xcrun").args(["swiftc", "-g", "-Onone"]).arg(file).arg("-o").arg(&compiled)).await?;
                Ok(program(compiled, Vec::new()))
            }
        }
    }

    pub async fn paced(&self, fixture: &Fixture, program: &Program) -> Result<Paced, HarnessError> {
        const PACED: &str = "--paced";
        const STARTED: Duration = Duration::from_mins(2);
        fn parsed<T>(program: &Path, line: &str) -> Result<T, HarnessError>
        where T: FromStr<Err = ParseIntError> {
            line.parse().map_err(|source| HarnessError::Number { program: program.to_owned(), line: line.to_owned(), source })
        }
        let mut argv = program.launcher.iter().map(OsString::as_os_str).chain([program.path.as_os_str(), OsStr::new(PACED)]);
        let stderr = fs_err::tokio::File::create(self.root.join("program.stderr")).await?.into_std().await.into_file();
        let mut child = Command::new(argv.next().ok_or_else(|| io::Error::other("program without a command"))?)
            .args(argv)
            .env("TMPDIR", self.held.path())
            .current_dir(&self.root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::from(stderr))
            .kill_on_drop(true)
            .spawn()?;
        let unpiped = || io::Error::other("program spawned without piped standard streams");
        let (stdin, stdout) = (child.stdin.take().ok_or_else(unpiped)?, child.stdout.take().ok_or_else(unpiped)?);
        let mut lines = BufReader::new(stdout).lines();
        let address = match fixture.language {
            Language::Javascript => {
                let line = written(&mut lines, &program.path, STARTED).await?;
                let inspector = url::Url::parse(&line).map_err(|source| HarnessError::Inspector { program: program.path.clone(), line: line.clone(), source })?;
                inspector.socket_addrs(|| None)?.into_iter().next()
            }
            Language::Python | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift => None,
        };
        let pid = parsed(&program.path, &written(&mut lines, &program.path, STARTED).await?)?;
        Ok(Paced { program: program.path.clone(), child, stdin, lines, target: address.map_or(Target::Pid(pid), Target::Address), pid })
    }

    #[must_use]
    pub fn settings(&self, numbers: &[(u32, &str)]) -> insta::Settings {
        let mut settings = insta::Settings::clone_current();
        settings.set_prepend_module_to_snapshot(false);
        settings.set_snapshot_path(Path::new(env!("CARGO_MANIFEST_DIR")).join("snapshots"));
        let paths = [(self.root.to_string(), "[folder]"), (format!("/private{}", self.temporary), "[tmpdir]"), (self.temporary.to_string(), "[tmpdir]"), (self.repository.to_string(), "[repo]")];
        for (path, replacement) in paths {
            settings.add_filter(&regex::escape(&path), replacement);
        }
        for (number, label) in numbers {
            settings.add_filter(&format!("\\b{number}\\b"), format!("[{label}]"));
        }
        settings.add_filter("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", "[uuid]");
        settings.add_filter(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z", "[time]");
        settings.add_filter("0x[0-9a-fA-F]{6,}", "[address]");
        settings.add_filter(r"\\u001b\[[0-9;]*m", "");
        settings.add_filter("thread [0-9]{5,}", "thread [thread]");
        settings.add_filter("process [0-9]+", "process [pid]");
        settings.add_filter("127\\.0\\.0\\.1:[0-9]+", "127.0.0.1:[port]");
        settings.add_filter(r"\[[0-9]{3,}\]", "[pid]");
        settings.add_filter(r#"[^\s"]*/\.rustup/toolchains/[^\s"]+"#, "[toolchain]");
        settings.add_filter(r#"[^\s"]*/mise/installs/[^\s"]+"#, "[tool]");
        settings
    }

    pub async fn ended(&self) -> io::Result<usize> {
        let root = self.root.clone();
        let waited = task::spawn_blocking(move || {
            let mut system = System::new().map_err(io::Error::other)?;
            system.refresh_processes_specifics(ProcessesToUpdate::All, true, ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always));
            let started = Vec::from_iter(system.processes().values().filter(|process| process.cwd().is_some_and(|folder| folder.starts_with(root.as_std_path()))));
            let signalled = Vec::from_iter(started.into_iter().filter(|process| process.kill_with(Signal::Term) == Some(true)));
            Ok::<_, io::Error>(signalled.into_iter().filter_map(sysinfo::Process::wait).count())
        });
        waited.await.map_err(io::Error::other)?
    }
}

#[derive(Debug)]
pub struct Conversation {
    connection: &'static str,
    running: RunningService<RoleClient, ()>,
    session: Option<String>,
}

impl Conversation {
    pub fn session(&self) -> Result<&str, HarnessError> { self.session.as_deref().ok_or(HarnessError::Unopened { connection: self.connection }) }

    pub async fn call(&mut self, transcript: &mut Vec<Exchange>, call: Call) -> Result<(), HarnessError> {
        const UNORDERED: &str = "output: [console] warning: This version of LLDB has no plugin for the language \"rust\". Inspection of frame variables will be limited.";
        const NAMED: &str = "session: ";
        let tool = <&'static str>::from(&call.request);
        let (opens, names) = match &call.request {
            Request::Session(Lifecycle::Launch { .. } | Lifecycle::Attach { .. }) => (true, false),
            Request::Session(Lifecycle::List) => (false, false),
            Request::Session(Lifecycle::Restart | Lifecycle::Detach { .. }) | Request::Read { .. } | Request::Evaluate { .. } | Request::Resume { .. } => (false, true),
        };
        let call = Call { session: call.session.or_else(|| self.session.clone().filter(|_| names)), ..call };
        let encoded = serde_json::to_value(&call).map_err(|source| HarnessError::Encoded { tool, source })?;
        let arguments: JsonObject = serde_path_to_error::deserialize(encoded).map_err(|source| HarnessError::Arguments { tool, source })?;
        let answered = self.running.peer().call_tool(CallToolRequestParams::new(tool).with_arguments(arguments)).await;
        let (failed, answer) = match answered {
            Ok(CallToolResult { content, is_error, .. }) =>
                (is_error == Some(true), content.iter().filter_map(|block| block.as_text()).flat_map(|text| text.text.lines().map(str::to_owned)).collect::<Vec<_>>()),
            Err(ServiceError::McpError(refused)) => (true, refused.message.lines().map(str::to_owned).collect()),
            Err(source) => return Err(HarnessError::Called { connection: self.connection, tool, source: Box::new(source) }),
        };
        if opens && !failed {
            self.session = answer.iter().find_map(|line| line.strip_prefix(NAMED)).map(str::to_owned);
        }
        transcript.push(Exchange { connection: self.connection, tool, arguments: call, failed, answer: answer.into_iter().filter(|line| line != UNORDERED).collect() });
        Ok(())
    }
}

#[derive(Debug)]
pub struct Paced {
    program: PathBuf,
    child: Child,
    stdin: ChildStdin,
    lines: Lines<BufReader<ChildStdout>>,
    target: Target,
    pid: u32,
}

impl Paced {
    #[must_use]
    pub const fn target(&self) -> Target { self.target }

    #[must_use]
    pub fn numbers(&self) -> Vec<(u32, &'static str)> {
        let port = match self.target {
            Target::Address(address) => Some((u32::from(address.port()), "port")),
            Target::Pid(_) => None,
        };
        iter::once((self.pid, "pid")).chain(port).collect()
    }

    pub async fn step(&mut self) -> io::Result<()> {
        self.stdin.write_all(b"\n").await?;
        self.stdin.flush().await
    }

    pub async fn line(&mut self) -> Result<String, HarnessError> { written(&mut self.lines, &self.program, PRINTED).await }

    pub async fn closed(self) -> Result<(), HarnessError> {
        let Self { program, mut child, stdin, lines: _, target: _, pid: _ } = self;
        drop(stdin);
        let status = time::timeout(PRINTED, child.wait()).await.map_err(|source| HarnessError::Silent { program: program.clone(), waited: PRINTED, source })??;
        if status.success() { Ok(()) } else { Err(HarnessError::Exited { program, status }) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn written(lines: &mut Lines<BufReader<ChildStdout>>, program: &Path, within: Duration) -> Result<String, HarnessError> {
    let read = time::timeout(within, lines.next_line()).await.map_err(|source| HarnessError::Silent { program: program.to_owned(), waited: within, source })?;
    read?.ok_or_else(|| HarnessError::Ended { program: program.to_owned() })
}

fn decoded<T>(text: &str) -> Result<T, serde_path_to_error::Error<serde_json::Error>>
where T: DeserializeOwned {
    serde_path_to_error::deserialize(&mut serde_json::Deserializer::from_str(text))
}
