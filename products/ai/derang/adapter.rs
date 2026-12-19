use core::future::ready;
use core::iter;
use core::net::SocketAddr;
use core::pin::pin;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::ffi::{OsStr, OsString};
use std::path::Path;
use std::process::{Output, Stdio};
use std::{env, panic};

use camino::{FromPathBufError, Utf8Path, Utf8PathBuf};
use dap_types::ExceptionBreakpointsFilter;
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
use rasm_mcp::report::Row;
use schemars::JsonSchema;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tempfile::TempDir;
use tokio::process::Command;
use tokio::task;

use crate::dap::decoded;
use crate::errors::{DerangError, Fault};
use crate::session::{SourcePath, Suspension};
use crate::tools::{Launch, LaunchTarget, Start, Target};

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
    #[schemars(description = "C, C++, and Objective-C through lldb-dap from the routed workspace PATH, else Xcode's through xcrun")]
    Cpp,
    #[schemars(description = "Rust through CodeLLDB, with the formatters and std sources of the toolchain that built the program")]
    Rust,
    #[schemars(description = "Swift through the lldb-dap Xcode selects")]
    Swift,
    #[schemars(description = "ExtendScript, and JavaScript or TypeScript lowered to it, in an Adobe host, through Adobe's ExtendScript debugger core")]
    Extendscript,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(crate) struct Profile {
    pub(crate) kind: &'static str,
    pub(crate) console: &'static str = "",
    pub(crate) native: bool = false,
    pub(crate) refused: Option<Suspension> = None,
    pub(crate) pauses_on_attach: bool = false,
    entry: &'static str = "stopOnEntry",
}

#[derive(Debug, Clone, derive_more::Display)]
#[display("{}", iter::chain([program.as_str()], arguments.iter().map(String::as_str)).format(" "))]
pub(crate) struct Invocation {
    pub(crate) program: Utf8PathBuf,
    pub(crate) arguments: Vec<String>,
}

#[derive(Debug)]
pub(crate) struct Environment {
    pub(crate) folder: Utf8PathBuf,
    pub(crate) variables: BTreeMap<OsString, OsString>,
    pub(crate) root: Utf8PathBuf,
}

#[derive(Debug, derive_more::Display)]
pub(crate) enum Transport {
    Tcp(SocketAddr),
    #[display("{invocation}")]
    Process {
        invocation: Invocation,
        server: Option<(&'static str, TempDir)>,
    },
}

#[derive(Debug)]
pub(crate) struct Adapter {
    pub(crate) language: Language,
    pub(crate) transport: Transport,
    pub(crate) environment: Environment,
    pub(crate) root: Utf8PathBuf,
    pub(crate) release: Option<&'static str>,
    pub(crate) rows: Vec<Row>,
}

#[derive(Debug, Deserialize)]
struct Debugpy {
    python: Utf8PathBuf,
    version: (u8, u8),
    site: Utf8PathBuf,
}

impl Language {
    pub(crate) const fn profile(self) -> Profile {
        match self {
            Self::Javascript => Profile { kind: "pwa-node", pauses_on_attach: true, .. },
            Self::Python => Profile { kind: "debugpy", pauses_on_attach: true, .. },
            Self::Dotnet => Profile { kind: "coreclr", refused: Some(Suspension::Possible), entry: "stopAtEntry", .. },
            Self::Cpp | Self::Swift => Profile { kind: "lldb-dap", console: "`", native: true, .. },
            Self::Rust => Profile { kind: "lldb", native: true, .. },
            Self::Extendscript => Profile { kind: "extendscript", .. },
        }
    }

    pub(crate) fn arms_by_default(self, opened: &Target, filter: &ExceptionBreakpointsFilter) -> bool {
        let default = filter.default.unwrap_or_default();
        let named = |implied: &str| default || filter.filter == implied;
        match self {
            Self::Python if matches!(opened, Target::Attach(_)) => false,
            Self::Python if matches!(opened, Target::Launch(Launch { program: LaunchTarget::Test(_), .. })) => named("userUnhandled"),
            Self::Rust => named("rust_panic"),
            Self::Javascript | Self::Python | Self::Dotnet | Self::Cpp | Self::Swift | Self::Extendscript => default,
        }
    }
}

impl Invocation {
    fn new(program: impl Into<Utf8PathBuf>, arguments: impl IntoIterator<Item: Into<String>>) -> Self { Self { program: program.into(), arguments: arguments.into_iter().map(Into::into).collect() } }

    pub(crate) fn command(&self, Environment { folder, variables, .. }: &Environment) -> Command {
        let mut command = Command::new(&self.program);
        command.args(&self.arguments).current_dir(folder).env_clear().envs(variables);
        command
    }

    async fn output(&self, environment: &Environment) -> Result<Output, DerangError> {
        let ended = self.command(environment).stdin(Stdio::null()).kill_on_drop(true).output().await;
        ended.map_err(|source| Fault::Tool { invocation: Box::new(self.clone()), folder: environment.folder.clone(), source }.into())
    }

    async fn run(&self, environment: &Environment) -> Result<String, DerangError> {
        let Output { status, stdout, stderr } = self.output(environment).await?;
        let text = |bytes: Vec<u8>| String::from_utf8_lossy_owned(bytes).trim().to_owned();
        status.success().then(|| text(stdout)).ok_or_else(|| Fault::Exit { invocation: Box::new(self.clone()), folder: environment.folder.clone(), status, stderr: text(stderr) }.into())
    }

    fn decode<T>(&self, folder: &Utf8Path, text: &str) -> Result<T, DerangError>
    where T: DeserializeOwned {
        decoded(text.as_bytes()).map_err(|source| Fault::Decoded { invocation: Box::new(self.clone()), folder: folder.to_owned(), source }.into())
    }
}

impl Environment {
    pub(crate) async fn of(folder: Option<Utf8PathBuf>, caller: &Utf8Path) -> Result<Self, DerangError> {
        let folder = folder.map_or_else(|| caller.to_owned(), |folder| caller.join(folder));
        let root = match find_ancestor(&folder, ".git").await? {
            Some(root) => root,
            None if folder != caller => find_ancestor(caller, ".git").await?.unwrap_or_else(|| folder.clone()),
            None => folder.clone(),
        };
        let inherited = Self { folder, variables: env::vars_os().filter(|(key, _)| key != "MallocSpaceEfficient").collect(), root };
        match inherited.program("flakenv").await {
            Ok(program) => {
                let flakenv = Invocation::new(program, ["export", "json"]);
                let overlay = flakenv.decode::<BTreeMap<String, Option<String>>>(&inherited.folder, &flakenv.run(&inherited).await?)?;
                let mut variables = inherited.variables;
                overlay.into_iter().for_each(|(name, value)| match value {
                    Some(value) => drop(variables.insert(name.into(), value.into())),
                    None => drop(variables.remove(OsStr::new(&name))),
                });
                Ok(Self { variables, ..inherited })
            }
            Err(DerangError::Fault(Fault::Missing { source: which::Error::CannotFindBinaryPath, .. }))
                if !(cfg!(unix) && inherited.folder.ancestors().any(|dir| dir.join("flake.nix").is_file() && dir.join("flake.lock").is_file())) =>
                Ok(inherited),
            Err(error) => Err(error),
        }
    }

    async fn program(&self, name: &'static str) -> Result<Utf8PathBuf, DerangError> {
        let path = cfg_select! {
            windows => self.variables.iter().find_map(|(key, value)| key.eq_ignore_ascii_case(OsStr::new("PATH")).then_some(value)),
            _ => self.variables.get(OsStr::new("PATH")),
        };
        let (search, folder) = (path.cloned(), self.folder.clone());
        let found = task::spawn_blocking(move || which::which_in(name, search, folder)).await.unwrap_or_else(|joined| panic::resume_unwind(joined.into_panic())).map_err(|source| Fault::Missing {
            name,
            folder: self.folder.clone(),
            source,
        })?;
        Ok(Utf8PathBuf::try_from(found).map_err(FromPathBufError::into_io_error)?)
    }

    async fn has_program(&self, name: &'static str) -> Result<bool, DerangError> {
        self.program(name).await.map(|_| true).or_else(|error| matches!(error, DerangError::Fault(Fault::Missing { source: which::Error::CannotFindBinaryPath, .. })).then_some(false).ok_or(error))
    }

    async fn debugpy(&self, interpreter: Option<&Utf8Path>) -> Result<Debugpy, DerangError> {
        let probe = "import json, sys, sysconfig; print(json.dumps(dict(python=sys.executable, version=sys.version_info[:2], site=sysconfig.get_path('purelib'))))";
        let pinned = interpreter.into_iter().flat_map(|python| ["--python", python.as_str()]);
        let probing = Invocation::new("uvx", iter::chain(pinned, ["--from", "debugpy", "python", "-c", probe]));
        probing.decode(&self.folder, &probing.run(self).await?)
    }
}

impl Launch {
    pub(crate) async fn prepare(&self, start: &Start<Target>, caller: &Utf8Path, places: &[SourcePath]) -> Result<(Adapter, Value), DerangError> {
        let Self { program: target, args, env, python } = self;
        let (program, module, arguments, folder) = match target {
            LaunchTarget::Program(program) => (Some(program.as_path()), None, Cow::Borrowed(args.as_slice()), program.parent().map(Utf8Path::to_owned)),
            LaunchTarget::Module(module) => (None, Some(module.as_str()), Cow::Borrowed(args.as_slice()), None),
            LaunchTarget::Test(test) => {
                let base = start.cwd.as_ref().map_or_else(|| caller.to_owned(), |folder| caller.join(folder));
                let file = base.join(test.split_once("::").map_or(test.as_str(), |(file, _)| file));
                let folder = file.parent().unwrap_or(&base);
                let arguments = iter::chain([base.join(test).into_string(), "-x".to_owned()], args.iter().cloned()).collect();
                (None, Some("pytest"), Cow::Owned(arguments), Some(find_ancestor(folder, "pyproject.toml").await?.unwrap_or_else(|| folder.to_owned())))
            }
            LaunchTarget::Url(_) => (None, None, Cow::Borrowed(args.as_slice()), None),
        };
        let environment = Environment::of(start.cwd.clone().or(folder), caller).await?;
        let specific = match target {
            LaunchTarget::Url(url) if start.language == Language::Javascript => Ok(json!({ "type": "pwa-chrome", "url": url, "webRoot": environment.folder })),
            LaunchTarget::Program(_) if start.language == Language::Javascript => Ok(json!({ "outputCapture": "std", "autoAttachChildProcesses": start.children })),
            LaunchTarget::Program(_) | LaunchTarget::Module(_) | LaunchTarget::Test(_) if start.language == Language::Python =>
                Ok(json!({ "console": "internalConsole", "subProcess": start.children })),
            LaunchTarget::Program(assembly) if start.language == Language::Dotnet => {
                fs_err::tokio::metadata(assembly).await?;
                (assembly.extension() != Some("dll") || environment.has_program("dotnet").await?).ok_or_else(|| Fault::Host { program: assembly.clone(), folder: environment.folder.clone() })?;
                Ok(json!({ "console": "internalConsole" }))
            }
            LaunchTarget::Program(_) => Ok(json!({})),
            unlaunched @ (LaunchTarget::Module(_) | LaunchTarget::Test(_) | LaunchTarget::Url(_)) => Err(Fault::Unsupported { language: start.language, target: unlaunched.into() }),
        }?;
        let selected = python.as_deref().filter(|_| start.language == Language::Python);
        let finding = start.language == Language::Python && selected.is_none();
        let text = OptionFuture::from(program.filter(|_| finding).map(fs_err::tokio::read_to_string)).await.transpose()?;
        let inline = program.zip(text).filter(|(_, text)| text.lines().any(|line| line.trim_end() == "# /// script")).map(|(path, _)| path);
        let finder = match (finding, inline, environment.variables.get(OsStr::new("UV_PROJECT_ENVIRONMENT"))) {
            (false, ..) => None,
            (true, Some(inline), _) => {
                let locked = fs_err::tokio::try_exists(inline.with_added_extension("lock")).await?.then_some("--locked");
                Invocation::new("uv", iter::chain(["sync", "--script", inline.as_str()], locked)).run(&environment).await?;
                Some(Invocation::new("uv", ["python", "find", "--script", inline.as_str()]))
            }
            (true, None, Some(directory)) => {
                let directory = Utf8PathBuf::try_from(Path::new(directory).to_owned()).map_err(FromPathBufError::into_io_error)?;
                let installation = if directory.is_relative() { Utf8PathBuf::from(Invocation::new("uv", ["workspace", "dir"]).run(&environment).await?).join(directory) } else { directory };
                Some(Invocation::new("uv", ["python", "find", installation.as_str()]))
            }
            (true, None, None) => Some(Invocation::new("uv", ["python", "find"])),
        };
        let discovered = OptionFuture::from(finder.as_ref().map(|finder| finder.run(&environment))).await.transpose()?;
        let interpreter = selected.map(Utf8Path::to_owned).or_else(|| discovered.map(Utf8PathBuf::from));
        let interpreters = interpreter.as_ref().map(|found| [found]);
        let launched = json!({ "request": "launch", "program": program, "module": module, "args": arguments, "cwd": environment.folder, "env": env, "python": interpreters });
        configuration::adapter(start, environment, places, interpreter.as_deref(), program, None, merge(specific, &[launched])).await
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn find_ancestor(folder: &Utf8Path, marker: &str) -> Result<Option<Utf8PathBuf>, DerangError> {
    let probes = stream::iter(folder.ancestors()).then(async |ancestor| fs_err::tokio::try_exists(ancestor.join(marker)).await.map(|found| found.then(|| ancestor.to_owned())));
    Ok(pin!(probes.try_filter_map(|found| ready(Ok(found)))).try_next().await?)
}

fn merge(mut document: Value, patches: &[Value]) -> Value {
    patches.iter().for_each(|patch| json_patch::merge(&mut document, patch));
    document
}

pub(crate) mod attach;
pub(crate) mod configuration;
mod executable;
