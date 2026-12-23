use core::iter;
use core::net::SocketAddr;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::path::Path;

use camino::{FromPathBufError, Utf8Path, Utf8PathBuf};
use futures::future::OptionFuture;
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use super::{Environment, Invocation, Language, Prepared, configuration, find_ancestor, merge};
use crate::errors::{DerangError, Fault};
use crate::session::SourcePath;
use crate::session::breakpoints::{BreakpointSpec, ExceptionFilter};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Start<T, L = Language> {
    #[schemars(description = "Language debugged, read from the target when absent; give it with address, or for one of several runtimes a process holds")]
    pub(crate) language: L,
    #[serde(flatten)]
    pub(crate) target: T,

    #[schemars(with = "Option<String>", description = "Working folder whose project gives the environment; launch defaults to the folder of the program or test, attach to the target's")]
    pub(crate) cwd: Option<Utf8PathBuf>,
    #[serde(default)]
    #[schemars(description = "Stop at the first line or instruction, or as soon as the attach completes")]
    pub(crate) stop_on_entry: bool,
    #[serde(default)]
    #[schemars(description = "Follow child processes the program starts")]
    pub(crate) children: bool,
    #[serde(default)]
    #[schemars(description = "Adapter launch or attach keys laid over the generated configuration (initCommands, postRunCommands), a null removing a generated key")]
    pub(crate) settings: Map<String, Value>,

    #[serde(default)]
    #[schemars(description = "Source or function breakpoints to bind before execution; add data breakpoints after the first stop")]
    pub(crate) breakpoints: Vec<BreakpointSpec>,
    #[schemars(description = "Exception filters to arm; the adapter's defaults when absent")]
    pub(crate) exceptions: Option<Vec<ExceptionFilter>>,

    #[schemars(range(max = 300), description = "Seconds to wait for a stop or the exit; 10 for launch and 0 for attach when absent")]
    pub(crate) wait_seconds: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display, derive_more::From)]
pub(crate) enum Target {
    #[display("{}", _0.program)]
    Launch(Launch),
    Attach(AttachTarget),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema, strum::IntoStaticStr, derive_more::Display)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub(crate) enum LaunchTarget {
    #[schemars(description = "Program to run: a script, a built binary, a DLL, or a bundle; absolute")]
    Program(#[schemars(with = "String")] Utf8PathBuf),
    #[schemars(description = "Python: run this module in place of a program")]
    Module(String),
    #[schemars(description = "Python: pytest node id run by python, else uv's interpreter for cwd or the test's folder, stopping where it fails; a test outside its uv project takes it as cwd")]
    Test(String),
    #[schemars(description = "JavaScript: open this URL in a browser js-debug starts")]
    Url(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub(crate) struct Launch {
    #[serde(flatten)]
    pub(crate) program: LaunchTarget,
    #[serde(default)]
    pub(crate) args: Vec<String>,
    #[serde(default)]
    #[schemars(description = "Variables laid over the project's environment")]
    pub(crate) env: BTreeMap<String, String>,
    #[schemars(with = "Option<String>", description = "Python: interpreter to run; uv's choice for the program's folder, or for a script its metadata, when absent")]
    pub(crate) python: Option<Utf8PathBuf>,
}

impl Launch {
    pub(crate) async fn prepare<'places>(&self, start: &Start<Target>, caller: &Utf8Path, places: impl IntoIterator<Item = &'places SourcePath>) -> Result<Prepared, DerangError> {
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

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema, strum::IntoStaticStr, derive_more::Display)]
#[serde(rename_all = "lowercase")]
#[strum(serialize_all = "lowercase")]
pub(crate) enum AttachTarget {
    #[display("pid {_0}")]
    Pid(u32),
    #[schemars(description = "host:port of a debug adapter (debugpy, lldb-dap or CodeLLDB), Node inspector, or Chrome DevTools with settings type pwa-chrome")]
    Address(SocketAddr),
    #[schemars(description = "JavaScript: a Node-compatible inspector WebSocket URL (Node, workerd)")]
    Websocket(String),
    #[schemars(description = "JavaScript: UXP plug-in build folder or .idjs or .psjs script, loaded through UXP Developer Tools and unloaded when the session ends")]
    Uxp(#[schemars(with = "String")] Utf8PathBuf),
    #[schemars(description = "ExtendScript: the Adobe host's settings specifier")]
    Specifier(String),
    #[display("next launch of {_0}")]
    #[schemars(description = "Native: program path, attaching to its next launch (waitFor), as a test runner's debugger start needs")]
    Wait(#[schemars(with = "String")] Utf8PathBuf),
    #[serde(untagged)]
    #[display("core {core}")]
    Core {
        #[schemars(with = "String", description = "Native: core file read with program through lldb-dap or CodeLLDB coreFile")]
        core: Utf8PathBuf,
        #[schemars(with = "String", description = "Executable that wrote core")]
        program: Utf8PathBuf,
    },
}
