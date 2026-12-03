use core::future::ready;
use core::iter;
use core::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use core::pin::pin;
use core::time::Duration;
use std::collections::{BTreeMap, BTreeSet};
use std::error::Report;
use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::{env, io};

use camino::{Utf8Path, Utf8PathBuf};
use dap_types::ExceptionBreakpointsFilter;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use memchr::memmem;
use netstat2::{AddressFamilyFlags, ProtocolFlags, ProtocolSocketInfo, TcpSocketInfo, TcpState};
use nix::sys::signal::{self, Signal};
use nix::unistd;
#[cfg(target_os = "macos")]
use objc2_app_kit::NSWorkspace;
#[cfg(target_os = "macos")]
use objc2_foundation::{NSBundle, ns_string};
use object::{BinaryFormat, FileKind, NameOrOrdinal, Object as _, ReadCache};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use process_wrap::tokio::KillOnDrop;
use reqwest::{Client, Url, redirect};
use schemars::JsonSchema;
use serde::de::DeserializeOwned;
use serde::de::value::{self, MapDeserializer};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sysinfo::{Pid, Process, ProcessRefreshKind, ProcessStatus, ProcessesToUpdate, System, UpdateKind};
use tokio::io::AsyncReadExt as _;
use tokio::net::UnixListener;
use tokio::process::Command;
use tokio::time;

use crate::session::Place;
use crate::tools::{Attached, Launch, Launched, Opened, Start};
use crate::{Activation, DerangError, Fault, Retry};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema, derive_more::Display)]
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
    #[schemars(description = "ExtendScript, and JavaScript or TypeScript lowered to it, in an Adobe host, through Adobe's ExtendScript debugger core")]
    Extendscript,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Feature {
    Native,
    Built,
    Named,
    Mapped,
    Internal,
    Tracer,
    Delegated,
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
    Debugpy,
    Xcode,
    Rustc,
    Sysroot,
    Project,
    Msbuild,
    Probe,
    Remote,
    Extendscript,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub(crate) enum NodeActivation {
    #[display("SIGUSR1 activation disabled")]
    Disabled,
    #[display("its executable is not a recognized Node runtime")]
    Executable,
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
pub(crate) const GRACE: Duration = Duration::from_secs(3);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(crate) struct Profile {
    pub(crate) kind: &'static str,
    pub(crate) console: &'static str = "",
    features: &'static [Feature] = &[],
}

#[derive(Debug, Clone)]
pub(crate) struct Environment {
    pub(crate) folder: Utf8PathBuf,
    pub(crate) root: Utf8PathBuf,
    pub(crate) variables: BTreeMap<OsString, OsString>,
    path: OsString,
}

#[derive(Debug, Clone, derive_more::Display)]
pub(crate) enum Reach {
    Address(SocketAddr),
    #[display("{program}")]
    Pipes {
        program: Utf8PathBuf,
        arguments: Vec<String>,
    },
    #[display("{program}")]
    Announced {
        program: Utf8PathBuf,
        arguments: Vec<String>,
    },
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
    folder: Option<Utf8PathBuf>,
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
    unremote: String,
    #[serde(rename = "NODE_OPTIONS")]
    node_options: String,
}

impl Default for Environ {
    fn default() -> Self { Self { temporary: Utf8PathBuf::from("/tmp/"), suspend: Suspend::Free, unremote: String::new(), node_options: String::new() } }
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
#[serde(tag = "type", rename_all = "lowercase")]
enum InspectorTarget {
    Node {
        #[serde(rename = "webSocketDebuggerUrl")]
        websocket: Option<Url>,
    },
    #[serde(other)]
    Other,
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
    pub(crate) const fn profile(self) -> Profile {
        match self {
            Self::Javascript => Profile { kind: "pwa-node", features: &[Feature::Internal, Feature::Delegated], .. },
            Self::Python => Profile { kind: "debugpy", features: &[Feature::Named, Feature::Tracer], .. },
            Self::Dotnet => Profile { kind: "coreclr", features: &[Feature::Built, Feature::Mapped], .. },
            Self::Cpp | Self::Swift => Profile { kind: "lldb-dap", console: "`", features: &[Feature::Native, Feature::Built] },
            Self::Rust => Profile { kind: "lldb", features: &[Feature::Native, Feature::Built], .. },
            Self::Extendscript => Profile { kind: "extendscript", .. },
        }
    }

    pub(crate) fn arms(self, opened: &Opened, filter: &ExceptionBreakpointsFilter) -> bool {
        let named = |implied: &str| filter.default.unwrap_or_default() || filter.filter == implied;
        match (self, opened) {
            (Self::Python, Opened::Attach(_)) => false,
            (Self::Python, Opened::Launch(launch)) if matches!(launch.program, Launched::Test(_)) => named("userUnhandled"),
            (Self::Rust, Opened::Launch(_) | Opened::Attach(_)) => named("rust_panic"),
            (Self::Python, Opened::Launch(_)) | (Self::Javascript | Self::Dotnet | Self::Cpp | Self::Swift | Self::Extendscript, Opened::Launch(_) | Opened::Attach(_)) =>
                filter.default.unwrap_or_default(),
        }
    }
}

impl Profile {
    pub(crate) fn has(&self, feature: Feature) -> bool { self.features.contains(&feature) }
}

impl Step {
    const fn argv(self) -> (&'static str, &'static [&'static str]) {
        const PROBE: &str = "import json, sys, sysconfig; print(json.dumps(dict(version=sys.version_info[:2], site=sysconfig.get_path('purelib'))))";
        match self {
            Self::Mise => ("mise", &["env", "--json"]),
            Self::Sync => ("uv", &["sync", "--script"]),
            Self::Python => ("uv", &["python", "find"]),
            Self::Debugpy => ("python3", &["-c", "import importlib.util, json; print(json.dumps(importlib.util.find_spec('debugpy') is not None))"]),
            Self::Xcode => ("xcrun", &["--find", "lldb-dap"]),
            Self::Rustc => ("rustc", &["-vV"]),
            Self::Sysroot => ("rustc", &["--print", "sysroot"]),
            Self::Project => ("nx", &["show", "project", "--json"]),
            Self::Msbuild => ("dotnet", &["msbuild", "-getProperty:DeterministicSourcePaths"]),
            Self::Probe => ("python3", &["-c", PROBE]),
            Self::Remote => ("sudo", &["-n"]),
            Self::Extendscript => ("node", &["--print", "require.resolve('@rasm/extendscript/debug-adapter', { paths: process.argv.slice(1) })"]),
        }
    }

    async fn run(self, program: Option<&Utf8Path>, folder: &Utf8Path, variables: &BTreeMap<OsString, OsString>, extra: &[&str]) -> Result<String, DerangError> {
        let mut command = Command::new(program.map_or_else(|| OsStr::new(self.argv().0), |program| program.as_os_str()));
        command.args(self.argv().1).args(extra).current_dir(folder).env_clear().envs(variables).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let failed = |source| Fault::Tool { step: self, folder: folder.to_owned(), source };
        let child = rasm_process::grouped(command, GRACE).wrap(KillOnDrop).spawn().map_err(failed)?;
        let output = Box::into_pin(child.wait_with_output()).await.map_err(failed)?;
        let text = |bytes: Vec<u8>| String::from_utf8_lossy_owned(bytes).trim().to_owned();
        output.status.success().then(|| text(output.stdout)).ok_or_else(|| Fault::Exit { step: self, folder: folder.to_owned(), status: output.status, stderr: text(output.stderr) }.into())
    }

    fn decoded<T>(self, folder: &Utf8Path, text: &str) -> Result<T, DerangError>
    where T: DeserializeOwned {
        serde_path_to_error::deserialize(&mut serde_json::Deserializer::from_str(text)).map_err(|source| Fault::Decoded { step: self, folder: folder.to_owned(), source }.into())
    }
}

impl Environment {
    pub(crate) async fn of(folder: Option<Utf8PathBuf>, caller: &Utf8Path) -> Result<Self, DerangError> {
        let server = env::vars_os().filter(|(name, _)| !["VIRTUAL_ENV", "CONDA_PREFIX"].map(OsStr::new).contains(&name.as_os_str())).collect::<BTreeMap<_, _>>();
        let project = async |within: &Utf8Path| match which::which_in(Step::Mise.argv().0, server.get(OsStr::new("PATH")), within) {
            Err(which::Error::CannotFindBinaryPath) => Ok(server.clone()),
            Err(source) => Err(Fault::Missing { name: Step::Mise.argv().0, folder: within.to_owned(), source: Some(source) }.into()),
            Ok(_) => {
                let stated = Step::Mise.decoded::<BTreeMap<String, String>>(within, &Step::Mise.run(None, within, &server, &[]).await?)?;
                Ok::<_, DerangError>(iter::chain(server.clone(), stated.into_iter().map(|(name, value)| (name.into(), value.into()))).collect())
            }
        };
        let folder = folder.unwrap_or_else(|| caller.to_owned());
        let (own, theirs) = tokio::join!(project(&folder), project(caller));
        let (variables, theirs) = (own?, theirs?);
        let path = env::join_paths([&variables, &theirs].into_iter().filter_map(|held| held.get(OsStr::new("PATH"))).flat_map(env::split_paths))?;
        let marked = caller.ancestors().map(|ancestor| fs_err::exists(ancestor.join(".git")).map(|found| found.then_some(ancestor))).find_map(Result::transpose).transpose()?;
        Ok(Self { folder, root: marked.unwrap_or(caller).to_owned(), variables, path })
    }

    fn find(&self, name: &'static str) -> Result<Utf8PathBuf, DerangError> {
        self.executable(name)?.ok_or_else(|| Fault::Missing { name, folder: self.folder.clone(), source: Some(which::Error::CannotFindBinaryPath) }.into())
    }

    fn executable(&self, name: &'static str) -> Result<Option<Utf8PathBuf>, DerangError> {
        match which::which_in(name, Some(&self.path), &self.folder) {
            Ok(found) => Ok(Some(Utf8PathBuf::try_from(found)?)),
            Err(which::Error::CannotFindBinaryPath) => Ok(None),
            Err(source) => Err(Fault::Missing { name, folder: self.folder.clone(), source: Some(source) }.into()),
        }
    }

    fn find_file(&self, name: &'static str) -> Result<Utf8PathBuf, DerangError> {
        let present = |candidate: PathBuf| match fs_err::metadata(&candidate) {
            Ok(held) => Ok(held.is_file().then_some(candidate)),
            Err(error) if matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) => Ok(None),
            Err(error) => Err(error),
        };
        let found = env::split_paths(&self.path).map(|folder| present(folder.join(name))).find_map(Result::transpose).transpose()?;
        Ok(Utf8PathBuf::try_from(found.ok_or_else(|| Fault::Missing { name, folder: self.folder.clone(), source: None })?)?)
    }

    async fn run(&self, step: Step, extra: &[&str]) -> Result<String, DerangError> { step.run(None, &self.folder, &self.variables, extra).await }

    async fn adapter(&mut self, language: Language, address: Option<SocketAddr>, interpreter: Option<Utf8PathBuf>) -> Result<(Reach, Value), DerangError> {
        let piped = |program| Reach::Pipes { program, arguments: Vec::new() };
        let mut debuggee_python = None;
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
                let bases = [self.folder.as_str(), self.root.as_str()];
                let adapter = Step::Extendscript.run(Some(&self.find("node")?), &self.folder, &self.variables, &bases).await?;
                Reach::Pipes { program: helper.ok_or(Fault::Helper)?.into(), arguments: vec![adapter] }
            }
            (Language::Python | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift, Some(address)) => Reach::Address(address),
            (Language::Python, None) => {
                let program = match interpreter {
                    Some(interpreter) => interpreter,
                    None => self.run(Step::Python, &[]).await?.into(),
                };
                let alternative = self.executable("debugpy-adapter")?.filter(|adapter| adapter.parent() != program.parent());
                if let Some(adapter) = alternative
                    && !Step::Debugpy.decoded::<bool>(&self.folder, &Step::Debugpy.run(Some(&program), &self.folder, &self.variables, &[]).await?)?
                {
                    debuggee_python = Some(program);
                    piped(adapter)
                } else {
                    Reach::Pipes { program, arguments: vec!["-m".to_owned(), "debugpy.adapter".to_owned()] }
                }
            }
            (Language::Dotnet, None) => piped(self.find("dncdbg")?),
            (Language::Cpp, None) => piped(self.find("lldb-dap")?),
            (Language::Rust, None) => piped(self.find("codelldb")?),
            (Language::Swift, None) => piped(self.run(Step::Xcode, &[]).await?.into()),
        };
        let specific = match language {
            Language::Javascript => json!({ "pauseForSourceMap": true }),
            Language::Cpp | Language::Swift => json!({ "sourceMap": [[".", self.root]] }),
            Language::Rust => {
                let (described, sysroot) = tokio::join!(self.run(Step::Rustc, &[]), self.run(Step::Sysroot, &[]));
                let hash = described?.lines().find_map(|line| line.strip_prefix("commit-hash: ")).map(|hash| format!("/rustc/{hash}"));
                let sources = Utf8Path::new(&sysroot?).join("lib/rustlib/src/rust");
                json!({ "sourceLanguages": ["rust"], "relativePathBase": self.root, "sourceMap": hash.map(|hash| json!({ hash: sources })) })
            }
            Language::Python if let Some(python) = debuggee_python => json!({ "python": [python] }),
            Language::Python | Language::Dotnet | Language::Extendscript => json!({}),
        };
        Ok((reach, merged(json!({ "type": language.profile().kind }), [specific])))
    }

    async fn interpreter(&self, python: Option<&Utf8Path>, program: &Utf8Path) -> Result<Utf8PathBuf, DerangError> {
        let text = match python {
            Some(python) => return Ok(python.to_owned()),
            None => fs_err::tokio::read_to_string(program).await?,
        };
        if !text.lines().any(|line| line.trim_end() == "# /// script") {
            return Ok(self.run(Step::Python, &[]).await?.into());
        }
        let locked = fs_err::tokio::try_exists(program.with_added_extension("lock")).await?.then_some("--locked");
        self.run(Step::Sync, &iter::chain(locked, [program.as_str()]).collect_vec()).await?;
        Ok(self.run(Step::Python, &["--script", program.as_str()]).await?.into())
    }

    async fn verified(&self, program: &Utf8Path, arguments: &[String], sources: &[Place]) -> Result<(), DerangError> {
        if !fs_err::tokio::metadata(program).await?.is_dir() {
            let mut head = Vec::new();
            fs_err::tokio::File::open(program).await?.take(4096).read_to_end(&mut head).await?;
            FileKind::parse(head.as_slice()).map_err(|source| Fault::Object { program: program.to_owned(), source })?;
        }
        let absent = |error: &io::Error| matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory | io::ErrorKind::InvalidFilename);
        let product = async |named: Utf8PathBuf| {
            let file = match fs_err::tokio::metadata(&named).await {
                Ok(held) if held.is_dir() => named.join("Contents/MacOS").join(named.file_stem().unwrap_or_default()),
                Ok(_) => named,
                Err(error) if absent(&error) => return Ok(None),
                Err(error) => return Err(error),
            };
            let contents = async { Ok::<_, io::Error>((fs_err::tokio::read(&file).await?, fs_err::tokio::metadata(&file).await?.modified()?)) };
            match contents.await {
                Ok((bytes, made)) => Ok(Some((file, made, bytes))),
                Err(error) if absent(&error) => Ok(None),
                Err(error) => Err(error),
            }
        };
        let files = sources.iter().filter_map(|place| match place {
            Place::File(file) => Some(file),
            Place::Named(_) => None,
        });
        let named = iter::chain([program.to_owned()], arguments.iter().map(|argument| self.folder.join(argument))).filter(|_| !sources.is_empty());
        let modules = stream::iter(named).then(product).try_filter_map(|held| ready(Ok(held))).try_collect::<Vec<_>>().await?;
        let holders = files.filter_map(|source| Some((source, modules.iter().find(|(_, _, bytes)| source.file_name().is_some_and(|name| memmem::find(bytes, name.as_bytes()).is_some()))?)));
        let stale = stream::iter(holders).then(async |(source, (module, made, _))| {
            let changed = fs_err::tokio::metadata(source).await?.modified()?;
            Ok::<_, io::Error>((changed > *made).then(|| Fault::Stale { changed: source.clone(), module: module.clone() }))
        });
        pin!(stale.try_filter_map(|found| ready(Ok(found)))).try_next().await?.map_or(Ok(()), |stale| Err(stale.into()))
    }

    async fn tested(&self, test: &str) -> Result<Value, DerangError> {
        let workspace = fs_err::tokio::try_exists(self.root.join("nx.json")).await?;
        let file = Utf8Path::new(test.split_once("::").map_or(test, |(file, _)| file));
        let declared = stream::iter(file.ancestors().skip(1).filter(|_| workspace)).then(async |folder| {
            let manifest = folder.join("pyproject.toml");
            match fs_err::tokio::read_to_string(&manifest).await {
                Ok(stated) => toml::from_str::<Manifest>(&stated).map(|Manifest { project }| project).map_err(|source| DerangError::from(Fault::Manifest { manifest, source })),
                Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
                Err(error) => Err(error.into()),
            }
        });
        let Some(Named { name }) = pin!(declared.try_filter_map(|project| ready(Ok(project)))).try_next().await? else { return Ok(json!({})) };
        let shown = Step::Project.run(None, &self.root, &self.variables, &[name.as_str()]).await?;
        let Shown { targets: Targets { pytest } } = Step::Project.decoded(&self.root, &shown)?;
        let Some(Tested { options: Placed { cwd, env: Exported { environment } } }) = pytest else { return Ok(json!({})) };
        let venv = self.root.join(environment);
        let inherited = self.variables.get(OsStr::new("PATH")).into_iter().flat_map(env::split_paths);
        let path = Utf8PathBuf::try_from(PathBuf::from(env::join_paths(iter::chain([venv.join("bin").into_std_path_buf()], inherited))?))?;
        Ok(json!({ "python": [venv.join("bin/python")], "cwd": self.root.join(cwd), "env": { "VIRTUAL_ENV": venv, "UV_PROJECT_ENVIRONMENT": venv, "PATH": path } }))
    }
}

impl Target {
    pub(crate) fn read(pid: u32) -> Result<Self, DerangError> {
        let refresh = ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always).with_environ(UpdateKind::Always).with_exe(UpdateKind::Always).with_cmd(UpdateKind::Always);
        let system = processes(ProcessesToUpdate::Some(&[Pid::from_u32(pid)]), refresh)?;
        let process = system.process(Pid::from_u32(pid)).filter(|process| process.status() != ProcessStatus::Dead).ok_or(Fault::Gone { pid })?;
        let pairs = process.environ().iter().filter_map(|entry| entry.to_str()?.split_once('='));
        let environ = serde_path_to_error::deserialize(MapDeserializer::<_, value::Error>::new(pairs)).map_err(|source| Fault::Environ { pid, source })?;
        let owned = |path: Option<&Path>| path.and_then(Utf8Path::from_path).map(Utf8Path::to_owned);
        Ok(Self { pid, folder: owned(process.cwd()), executable: owned(process.exe()), arguments: process.cmd().to_vec(), environ })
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

    pub(crate) fn child_of(parent: u32) -> Result<Option<u32>, DerangError> {
        let system = processes(ProcessesToUpdate::All, ProcessRefreshKind::nothing())?;
        let children = system.processes().values().filter(|process| process.parent() == Some(Pid::from_u32(parent)));
        Ok(children.min_by_key(|process| process.start_time()).map(|process| process.pid().as_u32()))
    }

    fn pipe(&self) -> Result<&Utf8Path, DerangError> {
        let Environ { temporary, suspend, unremote: _, node_options: _ } = &self.environ;
        let prefix = format!("clr-debug-pipe-{}-", self.pid);
        let piped = fs_err::read_dir(temporary)?.map_ok(|entry| entry.file_name()).process_results(|mut names| names.any(|name| name.as_encoded_bytes().starts_with(prefix.as_bytes())))?;
        (piped || *suspend == Suspend::Held).then_some(temporary.as_path()).ok_or_else(|| Fault::Pipe { pid: self.pid, folder: temporary.clone() }.into())
    }

    async fn debugpy(&self, environment: &Environment) -> Result<SocketAddr, DerangError> {
        const INJECTED: Duration = Duration::from_secs(10);
        if let Some(address) = self.served(false)? {
            return Ok(address);
        }
        let refused = |python: &Utf8Path, cause| DerangError::from(Fault::Debugpy { pid: self.pid, python: python.to_owned(), cause });
        let python = self.executable.as_deref().ok_or_else(|| refused(Utf8Path::new("python3"), Unreachable::Unread))?;
        let probe = async |interpreter: &Utf8Path| Step::Probe.decoded::<Probed>(&environment.folder, &Step::Probe.run(Some(interpreter), &environment.folder, &environment.variables, &[]).await?);
        let Probed { version: (major, minor), site: _ } = probe(python).await?;
        let flagged =
            self.arguments.iter().tuple_windows().any(|(option, value)| option == "-X" && value == "disable-remote-debug") || self.arguments.iter().any(|option| option == "-Xdisable-remote-debug");
        let disabled = flagged || !self.environ.unremote.is_empty();
        match ((major, minor) < (3, 14), disabled) {
            (true, _) => return Err(refused(python, Unreachable::Older(major, minor))),
            (false, true) => return Err(refused(python, Unreachable::Disabled)),
            (false, false) => (),
        }
        let Probed { version: _, site } = probe(Utf8Path::new(&Step::Python.run(None, &environment.root, &environment.variables, &[format!("{major}.{minor}").as_str()]).await?)).await?;
        let held = tempfile::Builder::new().prefix("derang-").tempdir_in(&self.environ.temporary)?;
        let folder = Utf8PathBuf::try_from(held.path().to_owned())?;
        let (script, answer) = (folder.join("inject.py"), folder.join("answer.sock"));
        let listener = UnixListener::bind(&answer)?;
        let arguments = json!({ "site": site, "host": LOOPBACK, "answer": answer });
        fs_err::tokio::write(&script, [include_str!("inject.py"), &format!("answered({arguments})\n")].concat()).await?;
        let remote = [python.as_str(), "-c", "import sys; sys.remote_exec(int(sys.argv[1]), sys.argv[2])", &self.pid.to_string(), script.as_str()];
        Step::Remote.run(None, &environment.folder, &environment.variables, &remote).await?;
        let answered = async {
            let (mut stream, _) = listener.accept().await?;
            let mut text = String::new();
            stream.read_to_string(&mut text).await.map(|_| text)
        };
        let text = time::timeout(INJECTED, answered).await.map_err(|source| Retry::Activation { runtime: Activation::Python, pid: self.pid, limit: INJECTED, source })??;
        match Step::Remote.decoded(&folder, &text)? {
            Injected::Listening(port) => Ok(SocketAddr::from((Ipv4Addr::LOCALHOST, port))),
            Injected::Listened => self.served(true)?.ok_or_else(|| refused(python, Unreachable::Unserved)),
            Injected::Refused(refusal) => Err(Fault::Injected { pid: self.pid, refusal }.into()),
        }
    }

    fn served(&self, own: bool) -> Result<Option<SocketAddr>, DerangError> {
        let held = tcp_sockets()?.flat_map(|(pids, tcp)| pids.into_iter().map(move |pid| (pid, tcp.clone()))).collect_vec();
        let peers = held.iter().filter(|(pid, tcp)| *pid == self.pid && tcp.state == TcpState::Established && tcp.remote_addr.is_loopback()).map(|(_, tcp)| tcp.remote_port).collect::<BTreeSet<_>>();
        let adapters = held.iter().filter(|(_, tcp)| tcp.state == TcpState::Listen && peers.contains(&tcp.local_port)).map(|(pid, _)| Pid::from_u32(*pid)).collect_vec();
        let system = processes(ProcessesToUpdate::Some(&adapters), ProcessRefreshKind::nothing().with_exe(UpdateKind::Always))?;
        let interpreted = |pid: &&Pid| system.process(**pid).and_then(Process::exe).and_then(Utf8Path::from_path).is_some_and(|exe| Some(exe) == self.executable.as_deref());
        let serving = adapters.iter().filter(interpreted).map(|pid| pid.as_u32()).chain(own.then_some(self.pid)).collect::<BTreeSet<_>>();
        let client = held.iter().find(|(pid, tcp)| serving.contains(pid) && tcp.state == TcpState::Listen && !peers.contains(&tcp.local_port));
        Ok(client.map(|(_, tcp)| SocketAddr::new(tcp.local_addr, tcp.local_port)))
    }

    async fn inspector(&self) -> Result<Url, DerangError> {
        const OPENED: Duration = Duration::from_secs(5);
        let client = Client::builder().no_proxy().redirect(redirect::Policy::none()).timeout(Duration::from_millis(250)).build().map_err(io::Error::other)?;
        let existing = self.listeners()?;
        if let Some(websocket) = Self::inspection(&client, existing.iter().copied()).await {
            return Ok(websocket);
        }
        self.activate_inspector()?;
        time::timeout(OPENED, self.opened_inspector(&client, &existing)).await.map_err(|source| Retry::Activation { runtime: Activation::Node, pid: self.pid, limit: OPENED, source })?
    }

    async fn opened_inspector(&self, client: &Client, existing: &BTreeSet<SocketAddr>) -> Result<Url, DerangError> {
        let mut probes = time::interval(Duration::from_millis(100));
        loop {
            probes.tick().await;
            let opened = self.listeners()?;
            if let Some(websocket) = Self::inspection(client, opened.difference(existing).copied()).await {
                return Ok(websocket);
            }
        }
    }

    fn activate_inspector(&self) -> Result<(), DerangError> {
        let disabled = |argument: &OsStr| matches!(argument.to_str(), Some("--disable-sigusr1" | "--disable_sigusr1"));
        let options = self.environ.node_options.split_ascii_whitespace().map(|option| OsStr::new(option.trim_matches('"')));
        let refusal = |cause| Fault::NodeActivation { pid: self.pid, cause };
        if self.arguments.iter().map(OsString::as_os_str).chain(options).any(disabled) {
            return Err(refusal(NodeActivation::Disabled).into());
        }
        let executable = self.executable.as_deref().ok_or_else(|| refusal(NodeActivation::Executable))?;
        let cache = ReadCache::new(fs_err::File::open(executable)?.into_file());
        let unreadable = |source| Fault::Object { program: executable.to_owned(), source };
        let binary = object::File::parse(&cache).map_err(unreadable)?;
        let start: &[u8] = match binary.format() {
            BinaryFormat::MachO => b"__ZN4node5StartEiPPc",
            _ => b"_ZN4node5StartEiPPc",
        };
        let exported = binary.exports().and_then(|exports| exports.process_results(|mut symbols| symbols.any(|symbol| symbol.name() == NameOrOrdinal::Name(start)))).map_err(unreadable)?;
        let node = exported || binary.imports().and_then(|imports| imports.process_results(|mut symbols| symbols.any(|symbol| symbol.name() == NameOrOrdinal::Name(start)))).map_err(unreadable)?;
        if !node {
            return Err(refusal(NodeActivation::Executable).into());
        }
        signal::kill(unistd::Pid::from_raw(self.pid.cast_signed()), Signal::SIGUSR1).map_err(|source| Fault::Signal { signal: Signal::SIGUSR1, pid: self.pid, source }.into())
    }

    fn listeners(&self) -> Result<BTreeSet<SocketAddr>, DerangError> {
        let local = |tcp: TcpSocketInfo| {
            let address = match tcp.local_addr {
                IpAddr::V4(address) if address.is_unspecified() => Ipv4Addr::LOCALHOST.into(),
                IpAddr::V6(address) if address.is_unspecified() => Ipv6Addr::LOCALHOST.into(),
                address => address,
            };
            (tcp.state == TcpState::Listen && address.is_loopback()).then(|| SocketAddr::new(address, tcp.local_port))
        };
        let (owned, foreign): (BTreeSet<_>, BTreeSet<_>) = tcp_sockets()?
            .filter_map(|(pids, tcp)| Some((local(tcp)?, pids.as_slice() == [self.pid])))
            .partition_map(|(address, owned)| if owned { Either::Left(address) } else { Either::Right(address) });
        Ok(&owned - &foreign)
    }

    async fn inspection(client: &Client, addresses: impl Iterator<Item = SocketAddr>) -> Option<Url> {
        let discover = async |address: SocketAddr| -> Result<Option<Url>, reqwest::Error> {
            let response = client.get(format!("http://{address}/json/list")).send().await?.error_for_status()?;
            let endpoint = response.url().clone();
            let targets = response.json::<Vec<InspectorTarget>>().await?;
            Ok(targets.into_iter().find_map(|target| match target {
                InspectorTarget::Node { websocket } =>
                    websocket.filter(|found| found.scheme() == "ws" && found.host() == endpoint.host() && found.port_or_known_default() == endpoint.port_or_known_default()),
                InspectorTarget::Other => None,
            }))
        };
        let found = stream::iter(addresses).map(discover).buffer_unordered(8).filter_map(|answer| {
            ready(match answer {
                Ok(target) => target,
                Err(error) => {
                    tracing::trace!({ EXCEPTION_MESSAGE } = %Report::new(error), "listener did not return a Node inspector");
                    None
                }
            })
        });
        pin!(found).next().await
    }
}

impl Adapter {
    pub(crate) async fn launched(start: &Start<Opened>, launch: &Launch, caller: &Utf8Path, sources: &[Place]) -> Result<(Self, Value), DerangError> {
        let Launch { program: target, args, env, python, children } = launch;
        let program = match target {
            Launched::Program(program) => Some(program),
            Launched::Module(_) | Launched::Test(_) | Launched::Url(_) => None,
        };
        let mut environment = Environment::of(start.cwd.clone().or_else(|| program.and_then(|program| program.parent()).map(Utf8Path::to_owned)), caller).await?;
        if let Some(program) = program.filter(|_| start.language.profile().has(Feature::Built)) {
            environment.verified(program, args, sources).await?;
        }
        let debugpy = json!({ "console": "internalConsole", "justMyCode": true, "subProcess": children });
        let (specific, interpreter) = match (start.language, target) {
            (Language::Javascript, Launched::Url(url)) => (json!({ "type": "pwa-chrome", "url": url, "webRoot": environment.folder }), None),
            (Language::Javascript, Launched::Program(_)) =>
                (json!({ "runtimeExecutable": environment.find("node")?, "console": "internalConsole", "outputCapture": "std", "sourceMaps": true, "autoAttachChildProcesses": children }), None),
            (Language::Python, Launched::Test(test)) => {
                let test = start.cwd.as_deref().unwrap_or(caller).join(test).into_string();
                let arguments = iter::chain([test.clone(), "-x".to_owned()], args.iter().cloned()).collect_vec();
                (merged(json!({ "module": "pytest", "program": null, "args": arguments }), [debugpy, environment.tested(&test).await?]), python.clone())
            }
            (Language::Python, Launched::Module(module)) => (merged(json!({ "module": module, "program": null }), [debugpy]), python.clone()),
            (Language::Python, Launched::Program(script)) => (debugpy, Some(environment.interpreter(python.as_deref(), script).await?)),
            (Language::Dotnet, Launched::Program(_)) => (json!({ "stopAtEntry": start.stop_on_entry, "stopOnEntry": null, "justMyCode": true, "console": "internalConsole" }), None),
            (Language::Cpp | Language::Rust | Language::Swift | Language::Extendscript, Launched::Program(_)) => (json!({}), None),
            (
                language @ (Language::Javascript | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift | Language::Extendscript),
                unlaunched @ (Launched::Module(_) | Launched::Test(_) | Launched::Url(_)),
            )
            | (language @ Language::Python, unlaunched @ Launched::Url(_)) => return Err(Retry::Unsupported { language, target: unlaunched.into() }.into()),
        };
        let (reach, base) = environment.adapter(start.language, None, interpreter).await?;
        let launched = json!({ "request": "launch", "program": program, "args": args, "cwd": environment.folder, "env": env, "stopOnEntry": start.stop_on_entry });
        Ok((Self { language: start.language, reach, environment }, merged(launched, [base, specific, Value::Object(start.settings.clone())])))
    }

    pub(crate) async fn attached(start: &Start<Opened>, target: &Attached, caller: &Utf8Path) -> Result<(Self, Value), DerangError> {
        let target = match target {
            Attached::Pid(pid) => Attached::Pid(Target::read(*pid)?),
            Attached::Address(address) => Attached::Address(*address),
            Attached::Websocket(websocket) => Attached::Websocket(websocket.clone()),
            Attached::Specifier(specifier) => Attached::Specifier(specifier.clone()),
        };
        let folder = match &target {
            Attached::Pid(process) => process.folder.clone(),
            Attached::Address(_) | Attached::Websocket(_) | Attached::Specifier(_) => None,
        };
        let mut environment = Environment::of(start.cwd.clone().or(folder), caller).await?;
        let inspected = |address: SocketAddr| json!({ "continueOnAttach": !start.stop_on_entry, "address": address.ip().to_string(), "port": address.port() });
        let websocket = |address: &str| json!({ "continueOnAttach": !start.stop_on_entry, "websocketAddress": address });
        let connected = |address: SocketAddr| json!({ "connect": { "host": address.ip().to_string(), "port": address.port() }, "justMyCode": false });
        let (address, specific) = match (start.language, &target) {
            (Language::Javascript, Attached::Pid(process)) => (None, websocket(process.inspector().await?.as_str())),
            (Language::Javascript, Attached::Address(address)) => (None, inspected(*address)),
            (Language::Javascript, Attached::Websocket(address)) => (None, websocket(address)),
            (Language::Python, Attached::Pid(process)) => {
                let address = process.debugpy(&environment).await?;
                (Some(address), connected(address))
            }
            (Language::Python, Attached::Address(address)) => (Some(*address), connected(*address)),
            (Language::Dotnet, Attached::Pid(process)) => {
                environment.variables.insert("TMPDIR".into(), process.pipe()?.as_os_str().into());
                (None, json!({ "processId": process.pid }))
            }
            (Language::Dotnet, Attached::Address(address)) => (Some(*address), json!({})),
            (Language::Cpp | Language::Rust | Language::Swift, Attached::Pid(process)) => (None, json!({ "pid": process.pid, "stopOnEntry": start.stop_on_entry })),
            (Language::Cpp | Language::Rust | Language::Swift, Attached::Address(address)) => (Some(*address), json!({ "stopOnEntry": start.stop_on_entry })),
            (Language::Extendscript, Attached::Specifier(specifier)) => (None, json!({ "specifier": specifier })),
            (language @ Language::Extendscript, unattached @ (Attached::Pid(_) | Attached::Address(_) | Attached::Websocket(_)))
            | (
                language @ (Language::Javascript | Language::Python | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift),
                unattached @ (Attached::Websocket(_) | Attached::Specifier(_)),
            ) => return Err(Retry::Unsupported { language, target: unattached.into() }.into()),
        };
        let (reach, base) = environment.adapter(start.language, address, None).await?;
        Ok((Self { language: start.language, reach, environment }, merged(json!({ "request": "attach" }), [base, specific, Value::Object(start.settings.clone())])))
    }

    pub(crate) async fn outward(&self, file: &Utf8Path) -> Result<String, DerangError> {
        let (true, Ok(inside)) = (self.language.profile().has(Feature::Mapped), file.strip_prefix(&self.environment.root)) else { return Ok(file.to_string()) };
        let csproj = async |folder: &Utf8Path| {
            let listed = fs_err::tokio::read_dir(folder).await?;
            let entries = stream::try_unfold(listed, async |mut listing| listing.next_entry().await.map(|next| next.map(|entry| (entry.path(), listing))));
            let found = pin!(entries.try_filter(|path| ready(path.extension().is_some_and(|extension| extension == "csproj")))).try_next().await?;
            Ok::<_, DerangError>(found.map(Utf8PathBuf::try_from).transpose()?)
        };
        let projects = stream::iter(file.ancestors().skip(1).take_while(|folder| folder.starts_with(&self.environment.root))).then(csproj);
        let Some(project) = pin!(projects.try_filter_map(|found| ready(Ok(found)))).try_next().await? else { return Ok(file.to_string()) };
        let mapped = self.environment.run(Step::Msbuild, &[project.as_str()]).await?.trim().eq_ignore_ascii_case("true");
        Ok(if mapped { Utf8Path::new(BUILD_ROOT).join(inside).into_string() } else { file.to_string() })
    }

    pub(crate) fn inward(&self, path: &str) -> String {
        let original = path.strip_prefix("Source file extracted from PDB file. Original path: ").unwrap_or(path);
        match (self.language.profile().has(Feature::Mapped), original.strip_prefix(BUILD_ROOT).or_else(|| original.strip_prefix("//"))) {
            (true, Some(inside)) => self.environment.root.join(inside).into_string(),
            (true, None) | (false, _) => original.to_owned(),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn processes(pids: ProcessesToUpdate<'_>, refresh: ProcessRefreshKind) -> Result<System, DerangError> {
    let mut system = System::new()?;
    system.refresh_processes_specifics(pids, true, refresh);
    Ok(system)
}

fn tcp_sockets() -> Result<impl Iterator<Item = (Vec<u32>, TcpSocketInfo)>, DerangError> {
    let listed = netstat2::iterate_sockets_info(AddressFamilyFlags::IPV4 | AddressFamilyFlags::IPV6, ProtocolFlags::TCP)?;
    let read = listed.filter_map(|socket| socket.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "socket closed while read")).ok());
    Ok(read.filter_map(|socket| match socket.protocol_socket_info {
        ProtocolSocketInfo::Tcp(tcp) => Some((socket.associated_pids, tcp)),
        ProtocolSocketInfo::Udp(_) => None,
    }))
}

fn merged<const N: usize>(document: Value, patches: [Value; N]) -> Value {
    patches.into_iter().fold(document, |mut held, patch| {
        json_patch::merge(&mut held, &patch);
        held
    })
}
