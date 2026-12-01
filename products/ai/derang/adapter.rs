use core::future::ready;
use core::iter;
use core::net::{Ipv4Addr, SocketAddr};
use core::pin::pin;
use core::time::Duration;
use std::collections::{BTreeMap, BTreeSet};
use std::error::Report;
use std::ffi::{OsStr, OsString};
use std::path::Path;
use std::process::Stdio;
use std::{env, io};

use camino::{Utf8Path, Utf8PathBuf};
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use memchr::memmem;
use netstat2::{AddressFamilyFlags, ProtocolFlags, ProtocolSocketInfo, TcpState};
use nix::sys::signal::{self, Signal};
use nix::unistd;
#[cfg(target_os = "macos")]
use objc2_app_kit::NSWorkspace;
#[cfg(target_os = "macos")]
use objc2_foundation::{NSBundle, ns_string};
use object::FileKind;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use schemars::JsonSchema;
use serde::Deserialize;
use serde::de::value::{self, MapDeserializer};
use serde_json::{Value, json};
use sysinfo::{Pid, Process, ProcessRefreshKind, ProcessStatus, ProcessesToUpdate, System, UpdateKind};
use tokio::io::AsyncReadExt as _;
use tokio::net::TcpStream;
use tokio::process::Command;
use tokio::time;

use crate::tools::Started;
use crate::{Argument, DerangError, Fault, Reason};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, JsonSchema, derive_more::Display)]
#[serde(rename_all = "lowercase")]
#[display(rename_all = "lowercase")]
pub(crate) enum Language {
    #[schemars(description = "JavaScript and TypeScript in Node, browsers, workers, and workerd, through js-debug")]
    Javascript,
    #[schemars(description = "Python through debugpy")]
    Python,
    #[schemars(description = "C# and every CoreCLR program through DNCDbg")]
    Dotnet,
    #[schemars(description = "C, C++, and Objective-C through the LLVM lldb-dap of the project")]
    Cpp,
    #[schemars(description = "Rust through CodeLLDB and rustc's formatters")]
    Rust,
    #[schemars(description = "Swift through the lldb-dap Xcode selects")]
    Swift,
    #[schemars(description = "ExtendScript, and JavaScript or TypeScript lowered to it, in the Adobe host settings specifier names, through Adobe's ExtendScript debugger core")]
    Extendscript,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub(crate) enum Liveness {
    Running,
    Stopped,
    Gone,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display("{} {}", self.argv().0, self.argv().1.join(" "))]
pub(crate) enum Step {
    Mise,
    Sync,
    Python,
    Xcode,
    Rustc,
    Sysroot,
    Project,
    Msbuild,
    Probe,
    Remote,
    Extendscript,
}

#[derive(Debug, Clone, Copy, derive_more::Display)]
pub(crate) enum Unreachable {
    #[display("its executable unread")]
    Unread,
    #[display("Python {_0}.{_1} predates sys.remote_exec")]
    Older(u8, u8),
    #[display("its remote debugging disabled")]
    Disabled,
    #[display("its debugpy.listen port held at no socket it or its adapter owns")]
    Unserved,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
enum Suspend {
    #[serde(rename = "1")]
    Held,
    #[serde(other)]
    Free,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILD_ROOT: &str = "/_/";
pub(crate) const CODE: &str = "com.microsoft.VSCode";
pub(crate) const LOOPBACK: &str = "127.0.0.1";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Environment {
    pub(crate) folder: Utf8PathBuf,
    pub(crate) root: Utf8PathBuf,
    pub(crate) variables: BTreeMap<OsString, OsString>,
    path: OsString,
}

#[derive(Debug, Clone, derive_more::Display)]
pub(crate) enum Reach {
    #[display("{_0}")]
    Address(SocketAddr),
    #[display("{program}")]
    Pipes { program: Utf8PathBuf, arguments: Vec<String> },
    #[display("{program}")]
    Announced { program: Utf8PathBuf, arguments: Vec<String> },
}

#[derive(Debug, Clone)]
pub(crate) struct Adapter {
    pub(crate) language: Language,
    pub(crate) reach: Reach,
    pub(crate) environment: Environment,
}

#[derive(Debug, Clone)]
pub(crate) struct Target {
    pub(crate) pid: u32,
    pub(crate) folder: Option<Utf8PathBuf>,
    executable: Option<Utf8PathBuf>,
    arguments: Vec<OsString>,
    environ: Environ,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(default)]
struct Environ {
    #[serde(rename = "TMPDIR")]
    temporary: Utf8PathBuf,
    #[serde(rename = "DOTNET_DefaultDiagnosticPortSuspend")]
    suspend: Suspend,
    #[serde(rename = "PYTHON_DISABLE_REMOTE_DEBUG")]
    unremote: Option<String>,
}

impl Default for Environ {
    fn default() -> Self { Self { temporary: Utf8PathBuf::from("/tmp/"), suspend: Suspend::Free, unremote: None } }
}

#[derive(Debug, Deserialize)]
struct Probed {
    version: (u8, u8),
    site: Utf8PathBuf,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Injected {
    Listening(u16),
    Listened,
    Refused(String),
}

#[derive(Debug, Deserialize)]
struct Manifest {
    project: Option<Named>,
}

#[derive(Debug, Deserialize)]
struct Named {
    name: String,
}

#[derive(Debug, Deserialize)]
struct Shown {
    targets: Targets,
}

#[derive(Debug, Deserialize)]
struct Targets {
    #[serde(rename = "test--pytest")]
    pytest: Option<Tested>,
}

#[derive(Debug, Deserialize)]
struct Tested {
    options: Placed,
}

#[derive(Debug, Deserialize)]
struct Placed {
    cwd: Utf8PathBuf,
    env: Exported,
}

#[derive(Debug, Deserialize)]
struct Exported {
    #[serde(rename = "UV_PROJECT_ENVIRONMENT")]
    environment: Utf8PathBuf,
}

impl Language {
    pub(crate) const fn command_prefix(self) -> &'static str {
        match self {
            Self::Cpp | Self::Swift => "`",
            Self::Javascript | Self::Python | Self::Dotnet | Self::Rust | Self::Extendscript => "",
        }
    }

    pub(crate) const fn native(self) -> bool {
        match self {
            Self::Cpp | Self::Rust | Self::Swift => true,
            Self::Javascript | Self::Python | Self::Dotnet | Self::Extendscript => false,
        }
    }
}

impl Step {
    const fn argv(self) -> (&'static str, &'static [&'static str]) {
        const PROBE: &str = "import json, sys, sysconfig; print(json.dumps(dict(version=sys.version_info[:2], site=sysconfig.get_path('purelib'))))";
        match self {
            Self::Mise => ("mise", &["env", "--json"]),
            Self::Sync => ("uv", &["sync", "--script"]),
            Self::Python => ("uv", &["python", "find"]),
            Self::Xcode => ("xcrun", &["--find", "lldb-dap"]),
            Self::Rustc => ("rustc", &["-vV"]),
            Self::Sysroot => ("rustc", &["--print", "sysroot"]),
            Self::Project => ("nx", &["show", "project", "--json"]),
            Self::Msbuild => ("dotnet", &["msbuild", "-getProperty:DeterministicSourcePaths"]),
            Self::Probe => ("python3", &["-c", PROBE]),
            Self::Remote => ("sudo", &["-n"]),
            Self::Extendscript => ("node", &["--print", "require.resolve('@rasm/extendscript/debug-adapter')"]),
        }
    }

    async fn run(self, folder: &Utf8Path, variables: &BTreeMap<OsString, OsString>, extra: &[&str]) -> Result<String, DerangError> {
        self.spawned(OsStr::new(self.argv().0), folder, variables, extra).await
    }

    async fn spawned(self, program: &OsStr, folder: &Utf8Path, variables: &BTreeMap<OsString, OsString>, extra: &[&str]) -> Result<String, DerangError> {
        let output = Command::new(program).args(self.argv().1).args(extra).current_dir(folder).env_clear().envs(variables).stdin(Stdio::null()).kill_on_drop(true).output().await;
        let output = output.map_err(|source| Reason::Failed.by(format_args!("{self} in {folder}"), source))?;
        let text = |bytes: Vec<u8>| String::from_utf8_lossy_owned(bytes).trim().to_owned();
        output.status.success().then(|| text(output.stdout)).ok_or_else(|| Reason::Failed.of(format_args!("{self} in {folder}\n  {}", text(output.stderr).lines().join("\n  "))))
    }
}

impl Environment {
    pub(crate) async fn of(folder: Option<Utf8PathBuf>, caller: &Utf8Path) -> Result<Self, DerangError> {
        let server = env::vars_os().filter(|(name, _)| !["VIRTUAL_ENV", "CONDA_PREFIX"].map(OsStr::new).contains(&name.as_os_str())).collect::<BTreeMap<_, _>>();
        let project = async |within: &Utf8Path| {
            let listed = match Step::Mise.run(within, &server, &[]).await {
                Err(DerangError::Failed { reason: _, subject: _, source: Fault::Io(failure) }) if failure.kind() == io::ErrorKind::NotFound => return Ok(server.clone()),
                listed => listed?,
            };
            serde_path_to_error::deserialize::<_, BTreeMap<String, String>>(&mut serde_json::Deserializer::from_str(&listed))
                .map(|stated| iter::chain(server.clone(), stated.into_iter().map(|(name, value)| (name.into(), value.into()))).collect())
                .map_err(|source| Reason::Unreadable.by(format_args!("{} in {within}", Step::Mise), source))
        };
        let folder = folder.unwrap_or_else(|| caller.to_owned());
        let (own, theirs) = tokio::join!(project(&folder), project(caller));
        let (variables, theirs) = (own?, theirs?);
        let path = env::join_paths([&variables, &theirs].into_iter().filter_map(|held| held.get(OsStr::new("PATH"))).flat_map(env::split_paths))
            .map_err(|source| Reason::Unreadable.by("PATH entries", source))?;
        let marked = caller.ancestors().map(|ancestor| fs_err::exists(ancestor.join(".git")).map(|found| found.then_some(ancestor))).find_map(Result::transpose);
        let root = marked.transpose().map_err(|source| Reason::Unreadable.by(caller, source))?.unwrap_or(caller).to_owned();
        Ok(Self { folder, root, variables, path })
    }

    fn find(&self, program: &'static str) -> Result<Utf8PathBuf, DerangError> {
        let found = which::which_in(program, Some(&self.path), &self.folder).map_err(|source| Reason::Missing.by(format_args!("{program} on the PATH of {}", self.folder), source))?;
        Utf8PathBuf::from_path_buf(found).map_err(|path| Reason::Unreadable.of(format_args!("{} as UTF-8", path.display())))
    }

    fn find_file(&self, name: &'static str) -> Result<Utf8PathBuf, DerangError> {
        let present = |candidate: Utf8PathBuf| match fs_err::metadata(&candidate) {
            Ok(held) => Ok(held.is_file().then_some(candidate)),
            Err(error) if matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) => Ok(None),
            Err(source) => Err(Reason::Unreadable.by(candidate, source)),
        };
        let candidates = env::split_paths(&self.path).filter_map(|folder| Utf8PathBuf::from_path_buf(folder.join(name)).ok());
        candidates.map(present).find_map(Result::transpose).transpose()?.ok_or_else(|| Reason::Missing.of(format_args!("{name} on the PATH of {}", self.folder)))
    }

    async fn run(&self, step: Step, extra: &[&str]) -> Result<String, DerangError> { step.run(&self.folder, &self.variables, extra).await }

    async fn adapter(&mut self, language: Language, started: &Started, address: Option<SocketAddr>) -> Result<(Reach, Value), DerangError> {
        let piped = |program| Reach::Pipes { program, arguments: Vec::new() };
        let reach = match (language, address) {
            (Language::Javascript, _) => Reach::Announced { program: self.find("node")?, arguments: vec![self.find_file("dapDebugServer.js")?.into_string(), "0".to_owned(), LOOPBACK.to_owned()] },
            (Language::Extendscript, _) => {
                let helper = cfg_select! {
                    target_os = "macos" => {{
                        let code = NSWorkspace::sharedWorkspace().URLForApplicationWithBundleIdentifier(ns_string!(CODE)).and_then(|url| NSBundle::bundleWithURL(&url));
                        let plugin = code.and_then(|bundle| bundle.privateFrameworksURL()).and_then(|folder| folder.URLByAppendingPathComponent(ns_string!("Code Helper (Plugin).app")));
                        plugin.and_then(|url| NSBundle::bundleWithURL(&url)).and_then(|bundle| bundle.executableURL()).and_then(|url| url.path()).map(|path| path.to_string())
                    }}
                    _ => None::<String>,
                };
                self.variables.insert("ELECTRON_RUN_AS_NODE".into(), "1".into());
                Reach::Pipes { program: helper.ok_or_else(|| Reason::Missing.of(format_args!("application {CODE}")))?.into(), arguments: vec![self.run(Step::Extendscript, &[]).await?] }
            }
            (Language::Python | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift, Some(address)) => Reach::Address(address),
            (Language::Python, None) => Reach::Pipes { program: self.interpreter(started).await?, arguments: vec!["-m".to_owned(), "debugpy.adapter".to_owned()] },
            (Language::Dotnet, None) => piped(self.find("dncdbg")?),
            (Language::Cpp, None) => piped(self.find("lldb-dap")?),
            (Language::Rust, None) => piped(self.find("codelldb")?),
            (Language::Swift, None) => piped(self.run(Step::Xcode, &[]).await?.into()),
        };
        let base = match language {
            Language::Javascript => json!({ "type": "pwa-node", "pauseForSourceMap": true }),
            Language::Python => json!({ "type": "debugpy" }),
            Language::Dotnet => json!({ "type": "coreclr" }),
            Language::Extendscript => json!({ "type": "extendscript" }),
            Language::Cpp | Language::Swift => json!({ "type": "lldb-dap", "sourceMap": [[".", self.root]] }),
            Language::Rust => {
                let (described, sysroot) = tokio::join!(self.run(Step::Rustc, &[]), self.run(Step::Sysroot, &[]));
                let hash = described?.lines().find_map(|line| line.strip_prefix("commit-hash: ")).map(|hash| format!("/rustc/{hash}"));
                let sources = Utf8Path::new(&sysroot?).join("lib/rustlib/src/rust");
                json!({ "type": "lldb", "sourceLanguages": ["rust"], "relativePathBase": self.root, "sourceMap": hash.map(|hash| json!({ hash: sources })) })
            }
        };
        Ok((reach, base))
    }

    async fn interpreter(&self, started: &Started) -> Result<Utf8PathBuf, DerangError> {
        let script = match (&started.python, &started.program) {
            (Some(python), _) => return Ok(python.clone()),
            (None, Some(program)) => {
                let text = fs_err::tokio::read_to_string(program).await.map_err(|source| Reason::Unreadable.by(program, source))?;
                text.lines().any(|line| line.trim_end() == "# /// script").then_some(program)
            }
            (None, None) => None,
        };
        let Some(script) = script else { return Ok(self.run(Step::Python, &[]).await?.into()) };
        let lock = script.with_added_extension("lock");
        let locked = fs_err::tokio::try_exists(&lock).await.map_err(|source| Reason::Unreadable.by(&lock, source))?.then_some("--locked");
        self.run(Step::Sync, &iter::chain(locked, [script.as_str()]).collect_vec()).await?;
        Ok(self.run(Step::Python, &["--script", script.as_str()]).await?.into())
    }

    async fn verified(&self, program: &Utf8Path, arguments: &[String], sources: &[Utf8PathBuf]) -> Result<(), DerangError> {
        let unreadable = |source| Reason::Unreadable.by(program, source);
        if !fs_err::tokio::metadata(program).await.map_err(unreadable)?.is_dir() {
            let mut head = Vec::new();
            fs_err::tokio::File::open(program).await.map_err(unreadable)?.take(4096).read_to_end(&mut head).await.map_err(unreadable)?;
            FileKind::parse(head.as_slice()).map_err(|source| Reason::NotObject.by(program, source))?;
        }
        let product = async |named: Utf8PathBuf| {
            let absent = |error: &io::Error| matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory | io::ErrorKind::InvalidFilename);
            let file = match fs_err::tokio::metadata(&named).await {
                Ok(held) if held.is_dir() => named.join("Contents/MacOS").join(named.file_stem().unwrap_or_default()),
                Ok(_) => named,
                Err(error) if absent(&error) => return Ok(None),
                Err(source) => return Err(Reason::Unreadable.by(named, source)),
            };
            let contents = async { Ok::<_, io::Error>((fs_err::tokio::read(&file).await?, fs_err::tokio::metadata(&file).await?.modified()?)) };
            match contents.await {
                Ok((bytes, made)) => Ok(Some((file, made, bytes))),
                Err(error) if absent(&error) => Ok(None),
                Err(source) => Err(Reason::Unreadable.by(file, source)),
            }
        };
        let named = iter::chain([program.to_owned()], arguments.iter().map(|argument| self.folder.join(argument))).filter(|_| !sources.is_empty());
        let modules = stream::iter(named).then(product).try_filter_map(|held| ready(Ok(held))).try_collect::<Vec<_>>().await?;
        let holders = sources.iter().filter_map(|source| Some((source, modules.iter().find(|(_, _, bytes)| source.file_name().is_some_and(|name| memmem::find(bytes, name.as_bytes()).is_some()))?)));
        let stale = stream::iter(holders).then(async |(source, (module, made, _))| {
            let changed = fs_err::tokio::metadata(source).await.and_then(|stated| stated.modified());
            changed.map(|changed| (changed > *made).then(|| (module.clone(), source.clone()))).map_err(|error| Reason::Unreadable.by(source, error))
        });
        match pin!(stale.try_filter_map(|found| ready(Ok(found)))).try_next().await? {
            Some((module, changed)) => Err(Reason::Stale.of(format_args!("{changed}, newer than {module}"))),
            None => Ok(()),
        }
    }

    async fn tested(&self, test: &str) -> Result<Value, DerangError> {
        let nx = self.root.join("nx.json");
        let workspace = fs_err::tokio::try_exists(&nx).await.map_err(|source| Reason::Unreadable.by(&nx, source))?;
        let file = Utf8Path::new(test.split_once("::").map_or(test, |(file, _)| file));
        let declared = stream::iter(file.ancestors().skip(1).filter(|_| workspace)).then(async |folder| {
            let manifest = folder.join("pyproject.toml");
            match fs_err::tokio::read_to_string(&manifest).await {
                Ok(stated) => toml::from_str::<Manifest>(&stated).map(|Manifest { project }| project).map_err(|source| Reason::Unreadable.by(&manifest, source)),
                Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
                Err(source) => Err(Reason::Unreadable.by(&manifest, source)),
            }
        });
        let Some(Named { name }) = pin!(declared.try_filter_map(|project| ready(Ok(project)))).try_next().await? else { return Ok(json!({})) };
        let shown = Step::Project.run(&self.root, &self.variables, &[name.as_str()]).await?;
        let decoded = serde_path_to_error::deserialize::<_, Shown>(&mut serde_json::Deserializer::from_str(&shown));
        let pytest = decoded.map_err(|source| Reason::Unreadable.by(format_args!("{} in {}", Step::Project, self.root), source))?.targets.pytest;
        let Some(Tested { options: Placed { cwd, env: Exported { environment } } }) = pytest else { return Ok(json!({})) };
        let venv = self.root.join(environment);
        let inherited = self.variables.get(OsStr::new("PATH")).into_iter().flat_map(env::split_paths);
        let path = env::join_paths(iter::chain([venv.join("bin").into_std_path_buf()], inherited)).map_err(|source| Reason::Unreadable.by("PATH entries", source))?;
        let path = path.into_string().map_err(|path| Reason::Unreadable.of(format_args!("{} as UTF-8", path.display())))?;
        Ok(json!({ "python": [venv.join("bin/python")], "cwd": self.root.join(cwd), "env": { "VIRTUAL_ENV": venv, "UV_PROJECT_ENVIRONMENT": venv, "PATH": path } }))
    }
}

impl Target {
    pub(crate) fn read(pid: u32) -> Result<Self, DerangError> {
        let refresh = ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always).with_environ(UpdateKind::Always).with_exe(UpdateKind::Always).with_cmd(UpdateKind::Always);
        let system = processes(ProcessesToUpdate::Some(&[Pid::from_u32(pid)]), refresh)?;
        let process = system.process(Pid::from_u32(pid)).filter(|process| process.status() != ProcessStatus::Dead).ok_or_else(|| Reason::Gone.of(pid))?;
        let pairs = process.environ().iter().filter_map(|entry| entry.to_str()?.split_once('='));
        let environ = serde_path_to_error::deserialize(MapDeserializer::<_, value::Error>::new(pairs)).map_err(|source| Reason::Unreadable.by(format_args!("environment of process {pid}"), source))?;
        let owned = |path: Option<&Path>| path.and_then(Utf8Path::from_path).map(Utf8Path::to_owned);
        Ok(Self { pid, folder: owned(process.cwd()), executable: owned(process.exe()), arguments: process.cmd().to_vec(), environ })
    }

    pub(crate) fn pipe(&self) -> Result<&Utf8Path, DerangError> {
        let Environ { temporary, suspend, unremote: _ } = &self.environ;
        let prefix = format!("clr-debug-pipe-{}-", self.pid);
        let listed = fs_err::read_dir(temporary)
            .and_then(|entries| entries.map_ok(|entry| entry.file_name()).process_results(|mut names| names.any(|name| name.as_encoded_bytes().starts_with(prefix.as_bytes()))));
        let piped = listed.map_err(|source| Reason::Unreadable.by(temporary, source))?;
        (piped || *suspend == Suspend::Held).then_some(temporary.as_path()).ok_or_else(|| Reason::Missing.of(format_args!("CoreCLR debugger pipe of pid {} in {temporary}", self.pid)))
    }

    pub(crate) fn liveness(pid: u32) -> Result<Liveness, DerangError> {
        let system = processes(ProcessesToUpdate::Some(&[Pid::from_u32(pid)]), ProcessRefreshKind::nothing())?;
        Ok(system.process(Pid::from_u32(pid)).map_or(Liveness::Gone, |process| match process.status() {
            ProcessStatus::Stop | ProcessStatus::Tracing | ProcessStatus::Suspended => Liveness::Stopped,
            ProcessStatus::Zombie | ProcessStatus::Dead => Liveness::Gone,
            ProcessStatus::Run
            | ProcessStatus::Waking
            | ProcessStatus::Idle
            | ProcessStatus::Sleep
            | ProcessStatus::Wakekill
            | ProcessStatus::Parked
            | ProcessStatus::LockBlocked
            | ProcessStatus::UninterruptibleDiskSleep
            | ProcessStatus::Unknown(_) => Liveness::Running,
        }))
    }

    pub(crate) async fn settled(pid: u32, done: impl Fn(Liveness) -> bool) -> Result<Liveness, DerangError> {
        loop {
            time::sleep(Duration::from_millis(200)).await;
            let read = Self::liveness(pid)?;
            if done(read) {
                return Ok(read);
            }
        }
    }

    pub(crate) fn child_of(parent: u32) -> Result<Option<u32>, DerangError> {
        let system = processes(ProcessesToUpdate::All, ProcessRefreshKind::nothing())?;
        let children = system.processes().values().filter(|process| process.parent() == Some(Pid::from_u32(parent)));
        Ok(children.min_by_key(|process| process.start_time()).map(|process| process.pid().as_u32()))
    }

    async fn debugpy(&self, environment: &Environment) -> Result<SocketAddr, DerangError> {
        const INJECTED: Duration = Duration::from_secs(10);
        if let Some(address) = self.served(false)? {
            return Ok(address);
        }
        let refused = |python: Option<&Utf8Path>, cause: Unreachable| {
            let python = python.unwrap_or_else(|| Utf8Path::new("python3"));
            Reason::Refused.of(format_args!("python attach by pid {}, {cause}; restart it under {python} -m debugpy --listen 127.0.0.1:5678, attach by address", self.pid))
        };
        let python = self.executable.as_deref().ok_or_else(|| refused(None, Unreachable::Unread))?;
        let probe = async |interpreter: &Utf8Path| {
            let stated = Step::Probe.spawned(interpreter.as_os_str(), &environment.folder, &environment.variables, &[]).await?;
            serde_path_to_error::deserialize::<_, Probed>(&mut serde_json::Deserializer::from_str(&stated))
                .map_err(|source| Reason::Unreadable.by(format_args!("{} in {}", Step::Probe, environment.folder), source))
        };
        let Probed { version: (major, minor), site: _ } = probe(python).await?;
        let flagged =
            self.arguments.iter().tuple_windows().any(|(option, value)| option == "-X" && value == "disable-remote-debug") || self.arguments.iter().any(|option| option == "-Xdisable-remote-debug");
        let disabled = flagged || self.environ.unremote.as_deref().is_some_and(|stated| !stated.is_empty());
        if let Some(cause) = ((major, minor) < (3, 14)).then_some(Unreachable::Older(major, minor)).or_else(|| disabled.then_some(Unreachable::Disabled)) {
            return Err(refused(Some(python), cause));
        }
        let Probed { version: _, site } = probe(Utf8Path::new(&Step::Python.run(&environment.root, &environment.variables, &[format!("{major}.{minor}").as_str()]).await?)).await?;
        let folder = tempfile::Builder::new().prefix("derang-").tempdir_in(&self.environ.temporary).map_err(|source| Reason::Unreadable.by(&self.environ.temporary, source))?;
        let held = Utf8Path::from_path(folder.path()).ok_or_else(|| Reason::Unreadable.of(format_args!("{} as UTF-8", folder.path().display())))?;
        let (script, partial, answer) = (held.join("inject.py"), held.join("answer.partial"), held.join("answer.json"));
        let injected = format!(
            concat!(
                "import json, os, sys\ndef stated():\n    try:\n        import debugpy\n    except ImportError:\n        sys.path.append({site})\n        import debugpy\n",
                "    from debugpy.server import api\n    return 'listened' if api.listen.called else dict(listening=debugpy.listen(('{loopback}', 0))[1])\n",
                "try:\n    answer = stated()\nexcept Exception as error:\n    answer = dict(refused=repr(error))\n",
                "with open({partial}, 'w') as file:\n    json.dump(answer, file)\nos.replace({partial}, {answer})\n",
            ),
            site = json!(site),
            loopback = LOOPBACK,
            partial = json!(partial),
            answer = json!(answer),
        );
        fs_err::tokio::write(&script, injected).await.map_err(|source| Reason::Unreadable.by(&script, source))?;
        Step::Remote
            .run(&environment.folder, &environment.variables, &[python.as_str(), "-c", "import sys; sys.remote_exec(int(sys.argv[1]), sys.argv[2])", self.pid.to_string().as_str(), script.as_str()])
            .await?;
        let mut ticks = time::interval(Duration::from_millis(100));
        let read = time::timeout(INJECTED, async {
            loop {
                ticks.tick().await;
                match fs_err::tokio::read(&answer).await {
                    Ok(bytes) => return Ok(bytes),
                    Err(error) if error.kind() == io::ErrorKind::NotFound => (),
                    Err(source) => return Err(Reason::Unreadable.by(&answer, source)),
                }
            }
        });
        let bytes = read.await.map_err(|source| Reason::Timeout.by(format_args!("process {} ran no Python in {} s, blocked in a call", self.pid, INJECTED.as_secs()), source))??;
        let decoded = serde_path_to_error::deserialize(&mut serde_json::Deserializer::from_slice(&bytes));
        match decoded.map_err(|source| Reason::Unreadable.by(&answer, source))? {
            Injected::Listening(port) => Ok(SocketAddr::from((Ipv4Addr::LOCALHOST, port))),
            Injected::Listened => self.served(true)?.ok_or_else(|| refused(Some(python), Unreachable::Unserved)),
            Injected::Refused(refusal) => Err(Reason::Refused.of(format_args!("debugpy in process {}: {refusal}", self.pid))),
        }
    }

    fn served(&self, own: bool) -> Result<Option<SocketAddr>, DerangError> {
        let listed = netstat2::iterate_sockets_info(AddressFamilyFlags::IPV4 | AddressFamilyFlags::IPV6, ProtocolFlags::TCP).map_err(|source| Reason::Unreadable.by("sockets", source))?;
        let read = listed.filter_map(|socket| socket.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "socket closed while read")).ok());
        let held = read
            .flat_map(|socket| match socket.protocol_socket_info {
                ProtocolSocketInfo::Tcp(tcp) => socket.associated_pids.into_iter().map(|pid| (pid, tcp.clone())).collect_vec(),
                ProtocolSocketInfo::Udp(_) => Vec::new(),
            })
            .collect_vec();
        let peers = held.iter().filter(|(pid, tcp)| *pid == self.pid && tcp.state == TcpState::Established && tcp.remote_addr.is_loopback()).map(|(_, tcp)| tcp.remote_port).collect::<BTreeSet<_>>();
        let adapters = held.iter().filter(|(_, tcp)| tcp.state == TcpState::Listen && peers.contains(&tcp.local_port)).map(|(pid, _)| Pid::from_u32(*pid)).collect_vec();
        let system = processes(ProcessesToUpdate::Some(&adapters), ProcessRefreshKind::nothing().with_exe(UpdateKind::Always))?;
        let interpreted = |pid: &&Pid| system.process(**pid).and_then(Process::exe).and_then(Utf8Path::from_path).is_some_and(|exe| Some(exe) == self.executable.as_deref());
        let serving = adapters.iter().filter(interpreted).map(|pid| pid.as_u32()).chain(own.then_some(self.pid)).collect::<BTreeSet<_>>();
        let client = held.iter().find(|(pid, tcp)| serving.contains(pid) && tcp.state == TcpState::Listen && !peers.contains(&tcp.local_port));
        Ok(client.map(|(_, tcp)| SocketAddr::new(tcp.local_addr, tcp.local_port)))
    }

    async fn inspector(&self) -> Result<SocketAddr, DerangError> {
        let address = SocketAddr::from((Ipv4Addr::LOCALHOST, 9229));
        signal::kill(unistd::Pid::from_raw(self.pid.cast_signed()), Signal::SIGUSR1).map_err(|source| Reason::Refused.by(format_args!("SIGUSR1 to process {}", self.pid), source))?;
        let mut ticks = time::interval(Duration::from_millis(100));
        let accepted = time::timeout(Duration::from_secs(5), async {
            loop {
                ticks.tick().await;
                match TcpStream::connect(address).await {
                    Ok(_) => return,
                    Err(error) => tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), %address, "inspector not accepting yet"),
                }
            }
        });
        accepted.await.map_err(|elapsed| Reason::Timeout.by(format_args!("inspector at {address}"), elapsed))?;
        Ok(address)
    }
}

impl Adapter {
    pub(crate) async fn launched(language: Language, mut environment: Environment, started: &Started, sources: &[Utf8PathBuf]) -> Result<(Self, Value), DerangError> {
        if let Some(program) = started.program.as_ref().filter(|_| language == Language::Dotnet || language.native()) {
            environment.verified(program, &started.args, sources).await?;
        }
        let specific = match (language, &started.url) {
            (Language::Javascript, Some(url)) => json!({ "type": "pwa-chrome", "url": url, "webRoot": environment.folder }),
            (Language::Javascript, None) =>
                json!({ "runtimeExecutable": environment.find("node")?, "console": "internalConsole", "outputCapture": "std", "sourceMaps": true, "autoAttachChildProcesses": started.children }),
            (Language::Python, _) => {
                let (target, isolated) = match (&started.test, &started.module, &started.program) {
                    (Some(test), _, _) => (
                        json!({ "module": "pytest", "program": null, "args": iter::chain([test.clone(), "-x".to_owned()], started.args.iter().cloned()).collect_vec() }),
                        environment.tested(test).await?,
                    ),
                    (None, Some(module), _) => (json!({ "module": module, "program": null }), json!({})),
                    (None, None, Some(_)) => (json!({}), json!({})),
                    (None, None, None) => return Err(Reason::Required.of(Argument::Launched)),
                };
                merged(target, [json!({ "console": "internalConsole", "redirectOutput": true, "justMyCode": true, "subProcess": started.children }), isolated])
            }
            (Language::Dotnet, _) => json!({ "stopAtEntry": started.stop_on_entry, "stopOnEntry": null, "justMyCode": true, "console": "internalConsole" }),
            (Language::Cpp | Language::Rust | Language::Swift | Language::Extendscript, _) => json!({}),
        };
        let (reach, base) = environment.adapter(language, started, None).await?;
        let launch = json!({ "request": "launch", "program": started.program, "args": started.args, "cwd": environment.folder, "env": started.env, "stopOnEntry": started.stop_on_entry });
        Ok((Self { language, reach, environment }, merged(json!({}), [launch, base, specific, Value::Object(started.settings.clone())])))
    }

    pub(crate) async fn attached(language: Language, mut environment: Environment, started: &Started, target: Option<&Target>) -> Result<(Self, Value), DerangError> {
        let (pid, stops) = (started.pid, started.stop_on_entry);
        let resolved = match (language, started.address, &started.websocket, target) {
            (Language::Javascript, None, None, Some(process)) => Some(process.inspector().await?),
            (Language::Python, None, _, Some(process)) => Some(process.debugpy(&environment).await?),
            (Language::Javascript | Language::Python | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift | Language::Extendscript, given, _, _) => given,
        };
        let specific = match (language, resolved, &started.websocket) {
            (Language::Javascript, _, Some(websocket)) => json!({ "continueOnAttach": !stops, "websocketAddress": websocket }),
            (Language::Javascript, Some(address), None) => json!({ "continueOnAttach": !stops, "address": address.ip().to_string(), "port": address.port() }),
            (Language::Python, Some(address), _) => json!({ "connect": { "host": address.ip().to_string(), "port": address.port() }, "justMyCode": false }),
            (Language::Javascript | Language::Python, None, _) => return Err(Reason::Required.of(Argument::Attached)),
            (Language::Dotnet, _, _) => json!({ "processId": pid }),
            (Language::Cpp | Language::Rust | Language::Swift, _, _) => json!({ "pid": pid, "stopOnEntry": stops }),
            (Language::Extendscript, _, _) => json!({}),
        };
        let (reach, base) = environment.adapter(language, started, resolved).await?;
        Ok((Self { language, reach, environment }, merged(json!({ "request": "attach" }), [base, specific, Value::Object(started.settings.clone())])))
    }

    pub(crate) async fn outward(&self, file: &Utf8Path) -> Result<String, DerangError> {
        let (Language::Dotnet, Ok(inside)) = (self.language, file.strip_prefix(&self.environment.root)) else { return Ok(file.to_string()) };
        let csproj = async |folder: &Utf8Path| -> Result<Option<Utf8PathBuf>, DerangError> {
            let unreadable = |source| Reason::Unreadable.by(folder, source);
            let entries = fs_err::tokio::read_dir(folder).await.map_err(unreadable)?;
            let listed = stream::try_unfold(entries, async |mut listing| listing.next_entry().await.map(|next| next.map(|entry| (entry.path(), listing))));
            let found = pin!(listed.try_filter(|path| ready(path.extension().is_some_and(|extension| extension == "csproj")))).try_next().await.map_err(unreadable)?;
            found.map(Utf8PathBuf::from_path_buf).transpose().map_err(|path| Reason::Unreadable.of(format_args!("{} as UTF-8", path.display())))
        };
        let projects = stream::iter(file.ancestors().skip(1).take_while(|folder| folder.starts_with(&self.environment.root))).then(csproj);
        let Some(project) = pin!(projects.try_filter_map(|found| ready(Ok(found)))).try_next().await? else { return Ok(file.to_string()) };
        let mapped = self.environment.run(Step::Msbuild, &[project.as_str()]).await?.trim().eq_ignore_ascii_case("true");
        Ok(if mapped { Utf8Path::new(BUILD_ROOT).join(inside).into_string() } else { file.to_string() })
    }

    pub(crate) fn inward(&self, path: &str) -> String {
        let original = path.strip_prefix("Source file extracted from PDB file. Original path: ").unwrap_or(path);
        match (self.language, original.strip_prefix(BUILD_ROOT).or_else(|| original.strip_prefix("//"))) {
            (Language::Dotnet, Some(inside)) => self.environment.root.join(inside).into_string(),
            (Language::Dotnet, None) | (Language::Javascript | Language::Python | Language::Cpp | Language::Rust | Language::Swift | Language::Extendscript, _) => original.to_owned(),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn processes(pids: ProcessesToUpdate<'_>, refresh: ProcessRefreshKind) -> Result<System, DerangError> {
    let mut system = System::new().map_err(|source| Reason::Unreadable.by("processes", source))?;
    system.refresh_processes_specifics(pids, true, refresh);
    Ok(system)
}

fn merged<const N: usize>(document: Value, patches: [Value; N]) -> Value {
    patches.into_iter().fold(document, |mut held, patch| {
        json_patch::merge(&mut held, &patch);
        held
    })
}
