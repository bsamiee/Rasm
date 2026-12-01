use core::iter;
use core::net::SocketAddr;
use std::collections::BTreeMap;
use std::ffi::{OsStr, OsString};
use std::process::Stdio;
use std::{env, io};

use camino::{Utf8Path, Utf8PathBuf};
use itertools::Itertools as _;
use schemars::JsonSchema;
use serde::Deserialize;
use serde_json::{Map, Value, json};
use sysinfo::{Pid, ProcessRefreshKind, ProcessStatus, ProcessesToUpdate, System, UpdateKind};
use tokio::process::Command;

use crate::DerangError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, JsonSchema, derive_more::Display, strum::VariantArray)]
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
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub(crate) enum Liveness {
    Running,
    Sleeping,
    Stopped,
    Zombie,
    Gone,
    Unknown,
}

#[derive(Debug, Clone, Copy)]
pub(crate) enum Transport {
    Stdio,
    Announced,
    Direct(SocketAddr),
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCRIPT_MARKER: &str = "# /// script";
const JS_DEBUG_SERVER: &str = "dapDebugServer.js";
const SOURCES: [&str; 12] = ["c", "cc", "cpp", "cxx", "h", "hpp", "m", "mm", "rs", "swift", "cs", "fs"];
const LIBLLDB: &str = "lldb/lib/liblldb.dylib";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct Environment {
    pub(crate) folder: Utf8PathBuf,
    pub(crate) root: Utf8PathBuf,
    pub(crate) variables: BTreeMap<OsString, OsString>,
    session: Option<OsString>,
}

#[derive(Debug, Clone)]
pub(crate) struct Adapter {
    pub(crate) language: Language,
    pub(crate) program: Option<Utf8PathBuf>,
    pub(crate) arguments: Vec<String>,
    pub(crate) transport: Transport,
    pub(crate) environment: Environment,
}

#[derive(Debug, Clone)]
pub(crate) struct Target {
    pub(crate) folder: Option<Utf8PathBuf>,
    pub(crate) executable: Option<Utf8PathBuf>,
    pub(crate) variables: BTreeMap<String, String>,
    pub(crate) liveness: Liveness,
}

#[derive(Debug, Clone, Default, Deserialize, JsonSchema)]
pub(crate) struct Launch {
    #[schemars(with = "Option<String>", description = "Program to run: a script, a built binary, a DLL, or a bundle; absolute")]
    pub(crate) program: Option<Utf8PathBuf>,
    #[schemars(description = "Arguments of the program")]
    #[serde(default)]
    pub(crate) args: Vec<String>,
    #[schemars(with = "Option<String>", description = "Working folder; defaults to the program's folder, and its project gives the environment")]
    pub(crate) cwd: Option<Utf8PathBuf>,
    #[schemars(description = "Variables laid over the project's environment")]
    #[serde(default)]
    pub(crate) env: BTreeMap<String, String>,
    #[schemars(description = "Python: run this module in place of a program")]
    pub(crate) module: Option<String>,
    #[schemars(description = "Python: one pytest node id; the launch runs the interpreter's own pytest and stops where the test fails under the userUnhandled filter")]
    pub(crate) test: Option<String>,
    #[schemars(with = "Option<String>", description = "Python: interpreter to run; derived from the script's uv metadata or the nearest .venv when absent")]
    pub(crate) python: Option<Utf8PathBuf>,
    #[schemars(description = "JavaScript: open this URL in a browser js-debug starts, in place of a program")]
    pub(crate) url: Option<String>,
    #[schemars(description = "Stop at the first line or instruction")]
    #[serde(default)]
    pub(crate) stop_on_entry: bool,
    #[schemars(description = "Follow child processes the program starts as sessions of their own")]
    #[serde(default)]
    pub(crate) children: bool,
    #[schemars(description = "Adapter launch keys laid over the generated configuration, for keys this tool does not state")]
    #[serde(default)]
    pub(crate) settings: Map<String, Value>,
}

#[derive(Debug, Clone, Default, Deserialize, JsonSchema)]
pub(crate) struct Attach {
    #[schemars(description = "Process id to attach to")]
    pub(crate) pid: Option<u32>,
    #[schemars(with = "Option<String>", description = "host:port of a listening debug server (debugpy.listen, a Node inspector)")]
    pub(crate) address: Option<SocketAddr>,
    #[schemars(description = "JavaScript: a CDP websocket URL (a page, a worker, workerd)")]
    pub(crate) websocket: Option<String>,
    #[schemars(with = "Option<String>", description = "Folder whose project gives the adapter's environment when the target's own folder cannot be read")]
    pub(crate) cwd: Option<Utf8PathBuf>,
    #[schemars(description = "Stop the target as soon as the attach completes")]
    #[serde(default)]
    pub(crate) stop_on_entry: bool,
    #[schemars(description = "Adapter attach keys laid over the generated configuration")]
    #[serde(default)]
    pub(crate) settings: Map<String, Value>,
}

impl Environment {
    pub(crate) async fn of(folder: &Utf8Path) -> Result<Self, DerangError> {
        let failed = |detail: String| DerangError::Environment { folder: folder.to_owned(), detail };
        let inherited = env::vars_os().collect::<BTreeMap<_, _>>();
        let mut command = Command::new("mise");
        command.arg("--cd").arg(folder).args(["env", "--json"]).stdin(Stdio::null()).kill_on_drop(true);
        let variables = match command.output().await {
            Ok(output) if output.status.success() => {
                let project =
                    serde_path_to_error::deserialize::<_, BTreeMap<String, String>>(&mut serde_json::Deserializer::from_slice(&output.stdout)).map_err(|source| failed(source.to_string()))?;
                inherited.into_iter().chain(project.into_iter().map(|(name, value)| (name.into(), value.into()))).collect()
            }
            Ok(output) => return Err(failed(String::from_utf8_lossy(&output.stderr).trim().to_owned())),
            Err(error) if error.kind() == io::ErrorKind::NotFound => inherited,
            Err(error) => return Err(failed(error.to_string())),
        };
        let root = folder.ancestors().find(|ancestor| fs_err::exists(ancestor.join(".git")).unwrap_or_default()).unwrap_or(folder).to_owned();
        Ok(Self { folder: folder.to_owned(), root, variables, session: None })
    }

    #[must_use]
    pub(crate) fn beside(self, session: &Self) -> Self { Self { session: session.variables.get(OsStr::new("PATH")).cloned(), ..self } }

    fn path(&self) -> Option<OsString> {
        let own = self.variables.get(OsStr::new("PATH")).map(OsString::as_os_str);
        env::join_paths(own.into_iter().chain(self.session.as_deref()).flat_map(env::split_paths)).ok()
    }

    fn missing(&self, program: &str) -> DerangError { DerangError::Missing { program: program.to_owned(), folder: self.folder.clone() } }

    pub(crate) fn find(&self, program: &str) -> Result<Utf8PathBuf, DerangError> {
        which::which_in(program, self.path().as_deref(), &self.folder).ok().and_then(|found| Utf8PathBuf::from_path_buf(found).ok()).ok_or_else(|| self.missing(program))
    }

    fn find_file(&self, name: &str) -> Result<Utf8PathBuf, DerangError> {
        self.path()
            .iter()
            .flat_map(env::split_paths)
            .filter_map(|folder| Utf8PathBuf::from_path_buf(folder).ok())
            .map(|folder| folder.join(name))
            .find(|candidate| is_file(candidate))
            .ok_or_else(|| self.missing(name))
    }
}

impl Target {
    #[must_use]
    pub(crate) fn read(pid: u32) -> Self {
        let blank = |liveness| Self { folder: None, executable: None, variables: BTreeMap::new(), liveness };
        let Ok(mut system) = System::new() else { return blank(Liveness::Unknown) };
        let refresh = ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always).with_environ(UpdateKind::Always).with_exe(UpdateKind::Always);
        system.refresh_processes_specifics(ProcessesToUpdate::Some(&[Pid::from_u32(pid)]), true, refresh);
        system.process(Pid::from_u32(pid)).map_or_else(
            || blank(Liveness::Gone),
            |process| Self {
                folder: process.cwd().and_then(Utf8Path::from_path).map(Utf8Path::to_owned),
                executable: process.exe().and_then(Utf8Path::from_path).map(Utf8Path::to_owned),
                variables: process.environ().iter().filter_map(|entry| entry.to_str()?.split_once('=').map(|(name, value)| (name.to_owned(), value.to_owned()))).collect(),
                liveness: liveness(process.status()),
            },
        )
    }
}

impl Adapter {
    pub(crate) async fn for_launch(language: Language, launch: &Launch, environment: Environment) -> Result<Self, DerangError> {
        let (program, arguments, transport) = match language {
            Language::Javascript => javascript(&environment)?,
            Language::Python => (Some(interpreter(launch, &environment).await?), python_adapter(), Transport::Stdio),
            Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift => native(language, &environment).await?,
        };
        Ok(Self { language, program, arguments, transport, environment })
    }

    pub(crate) async fn for_attach(language: Language, attach: &Attach, environment: Environment, target: Option<&Target>) -> Result<Self, DerangError> {
        let (program, arguments, transport) = match (language, attach.address) {
            (Language::Python, Some(address)) => (None, Vec::new(), Transport::Direct(address)),
            (Language::Python, None) => {
                let interpreter = target.and_then(|held| held.executable.clone()).map_or_else(|| environment.find("python3"), Ok)?;
                (Some(interpreter), python_adapter(), Transport::Stdio)
            }
            (Language::Javascript, _) => javascript(&environment)?,
            (Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift, _) => native(language, &environment).await?,
        };
        Ok(Self { language, program, arguments, transport, environment })
    }

    #[must_use]
    pub(crate) const fn adapter_id(&self) -> &'static str {
        match self.language {
            Language::Javascript => "pwa-node",
            Language::Python => "debugpy",
            Language::Dotnet => "coreclr",
            Language::Cpp | Language::Swift => "lldb-dap",
            Language::Rust => "lldb",
        }
    }

    pub(crate) fn launch(&self, launch: &Launch) -> Result<Value, DerangError> {
        let cwd = self.environment.folder.as_str();
        let root = self.environment.root.as_str();
        let program = launch.program.as_deref().map(Utf8Path::as_str);
        let runtime = self.program.as_deref().map(Utf8Path::as_str);
        let environment = Value::Object(launch.env.iter().map(|(name, value)| (name.clone(), Value::String(value.clone()))).collect());
        let generated = match (self.language, &launch.url) {
            (Language::Javascript, Some(url)) => json!({ "type": "pwa-chrome", "request": "launch", "url": url, "webRoot": cwd, "pauseForSourceMap": true }),
            (Language::Javascript, None) => json!({
                "type": "pwa-node", "request": "launch", "program": program, "args": launch.args, "cwd": cwd, "env": environment,
                "runtimeExecutable": runtime, "console": "internalConsole", "outputCapture": "std",
                "pauseForSourceMap": true, "sourceMaps": true, "autoAttachChildProcesses": launch.children, "stopOnEntry": launch.stop_on_entry,
            }),
            (Language::Python, _) => {
                let (target, arguments) = match (&launch.test, &launch.module, program) {
                    (Some(test), _, _) => (
                        json!({ "program": self.pytest()?.as_str() }),
                        iter::once(test.clone()).chain(["-x".to_owned(), "-p".to_owned(), "no:cacheprovider".to_owned()]).chain(launch.args.iter().cloned()).collect_vec(),
                    ),
                    (None, Some(module), _) => (json!({ "module": module }), launch.args.clone()),
                    (None, None, Some(script)) => (json!({ "program": script }), launch.args.clone()),
                    (None, None, None) => return Err(DerangError::Unstated { what: "program, module, or test" }),
                };
                merge(
                    json!({
                        "type": "debugpy", "request": "launch", "args": arguments, "cwd": cwd, "env": environment, "python": runtime.into_iter().collect_vec(),
                        "console": "internalConsole", "redirectOutput": true, "justMyCode": true, "subProcess": launch.children, "stopOnEntry": launch.stop_on_entry,
                    }),
                    target,
                )
            }
            (Language::Dotnet, _) => json!({
                "type": "coreclr", "request": "launch", "program": program, "args": launch.args, "cwd": cwd, "env": environment,
                "stopAtEntry": launch.stop_on_entry, "justMyCode": true, "console": "internalConsole", "sourceFileMap": { "/_": root },
            }),
            (Language::Cpp | Language::Swift, _) => json!({
                "type": "lldb-dap", "request": "launch", "program": program, "args": launch.args, "cwd": cwd, "env": environment, "stopOnEntry": launch.stop_on_entry, "sourceMap": [[".", root]],
            }),
            (Language::Rust, _) => json!({
                "type": "lldb", "request": "launch", "program": program, "args": launch.args, "cwd": cwd, "env": environment, "stopOnEntry": launch.stop_on_entry,
                "sourceLanguages": ["rust"], "relativePathBase": root,
            }),
        };
        Ok(merge(pruned(generated), Value::Object(launch.settings.clone())))
    }

    #[must_use]
    pub(crate) fn attach(&self, attach: &Attach) -> Value {
        let root = self.environment.root.as_str();
        let resumes = !attach.stop_on_entry;
        let generated = match (self.language, attach.pid, attach.address, &attach.websocket) {
            (Language::Javascript, _, _, Some(websocket)) => json!({ "type": "pwa-node", "request": "attach", "websocketAddress": websocket, "pauseForSourceMap": true, "continueOnAttach": resumes }),
            (Language::Javascript, _, Some(address), None) =>
                json!({ "type": "pwa-node", "request": "attach", "address": address.ip().to_string(), "port": address.port(), "pauseForSourceMap": true, "continueOnAttach": resumes }),
            (Language::Javascript, pid, None, None) =>
                json!({ "type": "pwa-node", "request": "attach", "processId": pid.map(|pid| pid.to_string()), "pauseForSourceMap": true, "continueOnAttach": resumes }),
            (Language::Python, _, Some(address), _) => json!({ "type": "debugpy", "request": "attach", "connect": { "host": address.ip().to_string(), "port": address.port() }, "justMyCode": false }),
            (Language::Python, pid, None, _) => json!({ "type": "debugpy", "request": "attach", "processId": pid, "justMyCode": false }),
            (Language::Dotnet, pid, _, _) => json!({ "type": "coreclr", "request": "attach", "processId": pid, "sourceFileMap": { "/_": root } }),
            (Language::Cpp | Language::Swift, pid, _, _) => json!({ "type": "lldb-dap", "request": "attach", "pid": pid, "stopOnEntry": attach.stop_on_entry, "sourceMap": [[".", root]] }),
            (Language::Rust, pid, _, _) => json!({ "type": "lldb", "request": "attach", "pid": pid, "stopOnEntry": attach.stop_on_entry, "sourceLanguages": ["rust"], "relativePathBase": root }),
        };
        merge(pruned(generated), Value::Object(attach.settings.clone()))
    }

    #[must_use]
    pub(crate) const fn command_prefix(&self) -> &'static str {
        match self.language {
            Language::Cpp | Language::Swift => "`",
            Language::Javascript | Language::Python | Language::Dotnet | Language::Rust => "",
        }
    }

    fn pytest(&self) -> Result<Utf8PathBuf, DerangError> {
        self.program.as_deref().and_then(Utf8Path::parent).map(|folder| folder.join("pytest")).filter(|script| is_file(script)).ok_or_else(|| self.environment.missing("pytest beside the interpreter"))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub(crate) fn liveness_of(pid: u32) -> Liveness {
    let Ok(mut system) = System::new() else { return Liveness::Unknown };
    system.refresh_processes_specifics(ProcessesToUpdate::Some(&[Pid::from_u32(pid)]), true, ProcessRefreshKind::nothing());
    system.process(Pid::from_u32(pid)).map_or(Liveness::Gone, |process| liveness(process.status()))
}

const fn liveness(status: ProcessStatus) -> Liveness {
    match status {
        ProcessStatus::Run | ProcessStatus::Waking | ProcessStatus::Idle => Liveness::Running,
        ProcessStatus::Stop | ProcessStatus::Tracing | ProcessStatus::Suspended => Liveness::Stopped,
        ProcessStatus::Zombie => Liveness::Zombie,
        ProcessStatus::Dead => Liveness::Gone,
        ProcessStatus::Sleep | ProcessStatus::Wakekill | ProcessStatus::Parked | ProcessStatus::LockBlocked | ProcessStatus::UninterruptibleDiskSleep | ProcessStatus::Unknown(_) => Liveness::Sleeping,
    }
}

fn javascript(environment: &Environment) -> Result<(Option<Utf8PathBuf>, Vec<String>, Transport), DerangError> {
    let server = environment.find_file(JS_DEBUG_SERVER)?;
    Ok((Some(environment.find("node")?), vec![server.into_string(), "0".to_owned(), "127.0.0.1".to_owned()], Transport::Announced))
}

fn python_adapter() -> Vec<String> { vec!["-m".to_owned(), "debugpy.adapter".to_owned()] }

async fn native(language: Language, environment: &Environment) -> Result<(Option<Utf8PathBuf>, Vec<String>, Transport), DerangError> {
    match language {
        Language::Dotnet => Ok((Some(environment.find("dncdbg")?), Vec::new(), Transport::Stdio)),
        Language::Cpp => Ok((Some(environment.find("lldb-dap")?), Vec::new(), Transport::Stdio)),
        Language::Rust => {
            let adapter = environment.find("codelldb")?;
            let library = adapter.parent().and_then(Utf8Path::parent).map(|extension| extension.join(LIBLLDB)).filter(|library| is_file(library));
            Ok((Some(adapter), library.map_or_else(Vec::new, |library| vec!["--liblldb".to_owned(), library.into_string()]), Transport::Stdio))
        }
        Language::Swift => {
            let output = Command::new("xcrun").args(["--find", "lldb-dap"]).stdin(Stdio::null()).output().await.map_err(|_| environment.missing("xcrun"))?;
            let succeeded = output.status.success();
            let found = String::from_utf8(output.stdout).ok().map(|text| text.trim().to_owned()).filter(|text| succeeded && !text.is_empty());
            found.map(|path| (Some(Utf8PathBuf::from(path)), Vec::new(), Transport::Stdio)).ok_or_else(|| environment.missing("xcrun lldb-dap"))
        }
        Language::Javascript | Language::Python => Err(DerangError::Unstated { what: "a native language" }),
    }
}

async fn interpreter(launch: &Launch, environment: &Environment) -> Result<Utf8PathBuf, DerangError> {
    if let Some(python) = &launch.python {
        return Ok(python.clone());
    }
    let script = launch.program.as_deref().filter(|program| fs_err::read_to_string(program).is_ok_and(|text| text.lines().any(|line| line.trim_end() == SCRIPT_MARKER)));
    if let Some(script) = script {
        let output = Command::new("uv").args(["python", "find", "--script"]).arg(script).current_dir(&environment.folder).env_clear().envs(&environment.variables).stdin(Stdio::null()).output().await;
        let found = output.ok().filter(|output| output.status.success()).and_then(|output| String::from_utf8(output.stdout).ok()).map(|text| Utf8PathBuf::from(text.trim()));
        return found.ok_or_else(|| environment.missing(&format!("uv python find --script {script}")));
    }
    let start = launch.program.as_deref().and_then(Utf8Path::parent).unwrap_or(&environment.folder);
    start
        .ancestors()
        .map(|folder| folder.join(".venv/bin/python"))
        .find(|candidate| is_file(candidate))
        .ok_or_else(|| DerangError::Missing { program: "a uv script header or a .venv above the program".to_owned(), folder: start.to_owned() })
}

#[must_use]
pub(crate) fn is_source(program: &Utf8Path) -> bool { program.extension().is_some_and(|extension| SOURCES.contains(&extension)) }

fn is_file(path: &Utf8Path) -> bool { fs_err::metadata(path).is_ok_and(|metadata| metadata.is_file()) }

fn pruned(value: Value) -> Value {
    match value {
        Value::Object(fields) => Value::Object(fields.into_iter().filter(|(_, field)| !field.is_null()).collect()),
        other @ (Value::Null | Value::Bool(_) | Value::Number(_) | Value::String(_) | Value::Array(_)) => other,
    }
}

fn merge(base: Value, over: Value) -> Value {
    match (base, over) {
        (Value::Object(mut base), Value::Object(over)) => {
            for (key, value) in over {
                let merged = match base.remove(&key) {
                    Some(held) => merge(held, value),
                    None => value,
                };
                base.insert(key, merged);
            }
            Value::Object(base)
        }
        (_, over) => over,
    }
}
