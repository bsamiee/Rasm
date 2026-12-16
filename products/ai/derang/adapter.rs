use core::convert::identity;
use core::future::ready;
use core::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use core::pin::pin;
#[cfg(target_os = "macos")]
use core::ptr::{self, NonNull};
use core::time::Duration;
use core::{fmt, iter};
use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet};
use std::error::Report;
use std::ffi::{OsStr, OsString};
use std::path::Path;
use std::process::{Output, Stdio};
use std::{env, fs, io, panic};

use camino::{FromPathBufError, Utf8Path, Utf8PathBuf};
use dap_types::ExceptionBreakpointsFilter;
use futures::future::OptionFuture;
use futures::{FutureExt as _, StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use memchr::memmem;
use netstat2::{AddressFamilyFlags, ProtocolFlags, ProtocolSocketInfo, TcpSocketInfo, TcpState};
#[cfg(unix)]
use nix::sys::signal::{Signal, kill};
#[cfg(unix)]
use nix::unistd;
#[cfg(target_os = "macos")]
use objc2_core_foundation::{CFBoolean, CFBundle, CFDictionary, CFNumber, CFRetained, CFString, CFType, CFURL};
#[cfg(target_os = "macos")]
use objc2_security::{SecCSFlags, SecCode, SecCodeSignatureFlags, SecStaticCode, kSecCSRequirementInformation, kSecCodeInfoEntitlementsDict, kSecCodeInfoFlags, kSecCodeInfoPlatformIdentifier};
use object::read::ReadCacheRange;
use object::read::macho::{FatArch, MachOFatFile32, MachOFatFile64};
use object::{BinaryFormat, FileKind, NameOrOrdinal, Object as _, ObjectSection as _, ReadCache, SectionKind};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::Row;
use reqwest::{Client, redirect};
use schemars::JsonSchema;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sysinfo::{Pid, ProcessRefreshKind, ProcessStatus, ProcessesToUpdate, System, UpdateKind};
use tempfile::TempDir;
use tokio::io::AsyncReadExt as _;
use tokio::net::TcpListener;
use tokio::process::Command;
use tokio::sync::oneshot;
use tokio::{task, time};
use tokio_stream::wrappers::IntervalStream;
use tokio_util::task::TaskTracker;

use crate::dap::decoded;
use crate::session::{HANDSHAKE, SourcePath, Suspension};
use crate::tools::{AttachTarget, Launch, LaunchTarget, Start, Target};
use crate::{DerangError, Fault, uxp};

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

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub(crate) enum Liveness {
    Running,
    Stopped,
    Gone,
}

#[derive(Debug, derive_more::Display)]
pub(crate) enum DebugpyFailure {
    #[display("its executable unread")]
    Unread,
    #[display("{_0} defines and imports no Py_BytesMain, so it embeds Python; call debugpy.listen((\"127.0.0.1\", 5678)) inside it, then attach by address")]
    Embedded(Utf8PathBuf),
    #[display(
        "sudo -n sys.remote_exec failed: {}; restart it as {executable} {debugpy} --listen 127.0.0.1:5678 {}, then attach by address 127.0.0.1:5678",
        String::from_utf8_lossy(stderr).trim(),
        arguments.iter().map(|argument| argument.display()).format(" ")
    )]
    Remote { stderr: Vec<u8>, executable: Utf8PathBuf, debugpy: Utf8PathBuf, arguments: Vec<OsString> },
    #[display(
        "no thread of it ran Python within {} s; read its stacks with sample {pid}{}",
        limit.as_secs(),
        fmt::from_fn(|text| match version {
            (3, 15..) | (4.., _) => write!(text, " or {executable} -m profiling.sampling dump -a {pid}"),
            (..=2, _) | (3, ..=14) => Ok(()),
        })
    )]
    Blocked { pid: u32, executable: Utf8PathBuf, version: (u8, u8), limit: Duration },
    #[display("debugpy is already listening, but its address could not be resolved. Attach by the address returned by debugpy.listen")]
    Unserved,
}

#[derive(Debug, derive_more::Display)]
pub(crate) enum InspectorFailure {
    #[display("SIGUSR1 activation disabled; restart it under --inspect=127.0.0.1:<port> on a free port, then attach by that address")]
    Disabled,
    #[display("its executable is not a recognized Node runtime")]
    Executable,
    #[display("no answer within {} s of SIGUSR1. Check the process's inspector settings and port, or start it with --inspect=127.0.0.1:0 and attach by the printed address", limit.as_secs())]
    Unanswered { limit: Duration },
}

#[cfg(target_os = "macos")]
#[derive(Debug, Clone, Copy, derive_more::Display)]
pub(crate) enum Signing {
    #[display("runs under the hardened runtime without the get-task-allow entitlement")]
    Hardened,
    #[display("is a platform binary, closed to debuggers under System Integrity Protection")]
    Platform,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const CODE: [&str; 2] = ["com.microsoft.VSCodeInsiders", "com.microsoft.VSCode"];
const RUSTC: &str = "/rustc/";
const PYTHON_MAIN: &[u8] = b"Py_BytesMain";
const NODE_START: &[u8] = cfg_select! {
    windows => b"?Start@node@@YAHHQEAPEAD@Z",
    unix => b"_ZN4node5StartEiPPc",
};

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
    /// Open flakenv GC root, keeping the selected toolchain alive while the session owns this adapter
    _toolchain_lease: Option<fs_err::tokio::File>,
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

#[derive(Debug, Clone, Copy)]
pub(crate) struct ProcessObservation {
    pid: u32,
    started: u64,
    pub(crate) liveness: Liveness,
}

#[derive(Debug)]
pub(crate) struct TargetProcess {
    pub(crate) pid: u32,
    folder: Option<Utf8PathBuf>,
    executable: Option<Utf8PathBuf>,
    arguments: Vec<OsString>,
    temporary: Utf8PathBuf,
    node_options: Option<String>,
    suspended: bool,
    disabled: Option<&'static str>,
}

#[derive(Debug, Deserialize)]
struct Debugpy {
    python: Utf8PathBuf,
    version: (u8, u8),
    site: Utf8PathBuf,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "lowercase")]
enum InjectionAnswer {
    Listening(IpAddr, u16),
    Listened,
    Refused(String),
}

#[derive(Debug, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
enum InspectorTarget {
    Node,
    #[serde(other)]
    Other,
}

impl Language {
    pub(crate) async fn of(target: &Target) -> Result<Option<Self>, DerangError> {
        fn compiled<'data>(image: &object::File<'data, ReadCacheRange<'data, fs::File>>) -> object::Result<Option<Language>> {
            let swift = image.sections().map(|section| Ok::<_, object::Error>(section.name()?.contains("swift5_"))).process_results(|mut swift| swift.any(identity))?;
            Ok(Some(match (swift, rustc_commit(image)?) {
                (true, _) => Language::Swift,
                (false, Some(_)) => Language::Rust,
                (false, None) => Language::Cpp,
            }))
        }
        fn interpreted<'data>(image: &object::File<'data, ReadCacheRange<'data, fs::File>>) -> object::Result<Option<Language>> {
            Ok(match imports_or_exports(image, NODE_START)? {
                Some(()) => Some(Language::Javascript),
                None => imports_or_exports(image, PYTHON_MAIN)?.map(|()| Language::Python),
            })
        }
        match target {
            Target::Launch(Launch { program: LaunchTarget::Module(_) | LaunchTarget::Test(_), .. }) => Ok(Some(Self::Python)),
            Target::Launch(Launch { program: LaunchTarget::Url(_), .. }) | Target::Attach(AttachTarget::Websocket(_) | AttachTarget::Uxp(_)) => Ok(Some(Self::Javascript)),
            Target::Attach(AttachTarget::Specifier(_)) => Ok(Some(Self::Extendscript)),
            Target::Attach(AttachTarget::Address(_)) => Ok(None),
            Target::Launch(Launch { program: LaunchTarget::Program(program), .. }) | Target::Attach(AttachTarget::Wait(program) | AttachTarget::Core { program, .. }) => match program.extension() {
                Some("py" | "pyw") => Ok(Some(Self::Python)),
                Some("js" | "cjs" | "mjs" | "ts" | "cts" | "mts") => Ok(Some(Self::Javascript)),
                Some("jsx" | "jsxinc") => Ok(Some(Self::Extendscript)),
                Some("dll") => Ok(Some(Self::Dotnet)),
                Some(_) | None => {
                    let apphost = Utf8Path::new(program.as_str().strip_suffix(env::consts::EXE_SUFFIX).unwrap_or(program.as_str()));
                    let hosted = fs_err::tokio::try_exists(apphost.with_added_extension("runtimeconfig.json")).await?;
                    if hosted { Ok(Some(Self::Dotnet)) } else { search_image(program, compiled).await }
                }
            },
            Target::Attach(AttachTarget::Pid(pid)) => {
                let process = TargetProcess::read(*pid).await?;
                let executable = process.executable.as_deref();
                let interpreter = OptionFuture::from(executable.map(|executable| search_image(executable, interpreted))).await.transpose()?.flatten();
                let piped = OptionFuture::from(executable.filter(|_| interpreter.is_none()).map(|_| process.debugger_pipe())).await.transpose()?.flatten();
                match (executable, interpreter, piped) {
                    (None, ..) => Ok(None),
                    (Some(_), Some(language), _) => Ok(Some(language)),
                    (Some(_), None, Some(_)) => Ok(Some(Self::Dotnet)),
                    (Some(executable), None, None) => search_image(executable, compiled).await,
                }
            }
        }
    }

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
    fn new(program: &str, arguments: impl IntoIterator<Item: Into<String>>) -> Self { Self { program: program.into(), arguments: arguments.into_iter().map(Into::into).collect() } }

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
        let inherited = Self { folder, variables: env::vars_os().filter(|(key, _)| key != "MallocSpaceEfficient").collect(), root, _toolchain_lease: None };
        match inherited.program("flakenv").await {
            Ok(program) => {
                let flakenv = Invocation::new(program.as_str(), ["export", "json"]);
                let overlay = flakenv.decode::<BTreeMap<String, Option<String>>>(&inherited.folder, &flakenv.run(&inherited).await?)?;
                let mut merged = inherited.variables;
                merged.retain(|key, _| key.to_str().is_none_or(|key| !overlay.contains_key(key)));
                merged.extend(overlay.into_iter().filter_map(|(key, value)| Some((OsString::from(key), OsString::from(value?)))));
                let toolchain_lease = OptionFuture::from(merged.get(OsStr::new("_FLAKENV_GCROOT")).map(fs_err::tokio::File::open)).await.transpose()?;
                let variables = merged.into_iter().filter(|(key, _)| key != "_FLAKENV_GCROOT").collect();
                Ok(Self { variables, _toolchain_lease: toolchain_lease, ..inherited })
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

    async fn adapter(
        mut self,
        start: &Start<Target>,
        places: &[SourcePath],
        interpreter: Option<&Utf8Path>,
        binary: Option<&Utf8Path>,
        address: Option<SocketAddr>,
        document: Value,
    ) -> Result<(Adapter, Value), DerangError> {
        let profile = start.language.profile();
        #[cfg(target_os = "macos")]
        OptionFuture::from(
            binary
                .filter(|_| profile.native && !matches!(start.target, Target::Attach(AttachTarget::Core { .. })))
                .map(Utf8Path::to_owned)
                .map(|program| task::spawn_blocking(move || Signing::of(&program).map(|signing| Fault::Signed { program, signing }))),
        )
        .await
        .transpose()
        .unwrap_or_else(|joined| panic::resume_unwind(joined.into_panic()))
        .flatten()
        .map_or(Ok(()), Err)?;
        let folders = iter::chain(binary.and_then(Utf8Path::parent), [self.folder.as_path()]);
        let marked = pin!(stream::iter(folders).then(|base| find_ancestor(base, ".git")).try_filter_map(|found| ready(Ok(found)))).try_next().await?;
        let root = marked.unwrap_or_else(|| self.folder.parent().map_or(&self.root, |_| &self.folder).clone());
        let handled = "process handle SIGUSR1 -p true -s false -n false".to_owned();
        let listed = places.iter().filter_map(|place| match place {
            SourcePath::File(file) => Some(format!("source list --file {file:?} --count 1")),
            SourcePath::Virtual(_) => None,
        });
        let (base, missing) = match start.language {
            Language::Javascript => {
                let temporary = self.variables.get(OsStr::new("TMPDIR")).map(|folder| folder.display().to_string());
                (json!({ "pauseForSourceMap": true, "cwd": self.folder, "env": { "TMPDIR": temporary } }), None)
            }
            Language::Python => (json!({ "variablePresentation": { "class": "inline", "function": "inline", "protected": "inline", "special": "group" } }), None),
            Language::Dotnet => (json!({ "sourceFileMap": { "/_": root } }), None),
            Language::Cpp | Language::Swift => {
                let commands = iter::chain([handled], listed).map(|command| format!("?{command}")).collect_vec();
                (json!({ "preRunCommands": commands, "sourceMap": [[".", root]], "enableAutoVariableSummaries": true }), None)
            }
            Language::Rust => {
                let commit = OptionFuture::from(binary.map(|binary| search_image(binary, rustc_commit))).await.transpose()?.flatten();
                let described = commit.as_deref().map(|commit| format!("commit-hash: {commit}"));
                let matches_commit = |text: &str| text.lines().any(|line| Some(line) == described.as_deref());
                let rustup = described.is_some() && self.has_program("rustup").await?;
                let rustc = described.is_some() && self.has_program("rustc").await?;
                let current = match OptionFuture::from(rustc.then_some(Invocation::new("rustc", ["-vV"]).run(&self))).await.transpose() {
                    Err(DerangError::Fault(Fault::Exit { .. })) if rustup => None,
                    outcome => outcome?,
                };
                let active = current.as_deref().is_some_and(matches_commit);
                let toolchains = OptionFuture::from((rustup && !active).then_some(Invocation::new("rustup", ["toolchain", "list", "--quiet"]).run(&self))).await.transpose()?;
                let versions = stream::iter(toolchains.iter().flat_map(|output| output.lines())).then(async |toolchain| {
                    let version = Invocation::new("rustup", ["run", toolchain, "rustc", "-vV"]).run(&self).await;
                    (toolchain, version)
                });
                let matching = versions.filter_map(|(toolchain, version)| {
                    ready(match version {
                        Ok(text) if matches_commit(&text) => Some(Ok(toolchain)),
                        Ok(_) => None,
                        Err(error) => Some(Err(error)),
                    })
                });
                let matched = pin!(matching).try_next().await?;
                let selecting = match (active, matched) {
                    (true, _) => Some((Invocation::new("rustc", ["--print", "sysroot"]), None)),
                    (false, Some(toolchain)) => Some((Invocation::new("rustup", ["run", toolchain, "rustc", "--print", "sysroot"]), Some(toolchain))),
                    (false, None) => None,
                };
                let sysroot = OptionFuture::from(selecting.as_ref().map(|(invocation, _)| invocation.run(&self))).await.transpose()?;
                let pinned = selecting.and_then(|(_, toolchain)| toolchain);
                self.variables.extend(pinned.map(|toolchain| ("RUSTUP_TOOLCHAIN".into(), toolchain.into())));
                let remedy =
                    pinned.map_or_else(|| "next: ensure rust-src is installed in the active toolchain".to_owned(), |toolchain| format!("next: rustup component add rust-src --toolchain {toolchain}"));
                let located = sysroot.map(|sysroot| (Utf8PathBuf::from(sysroot).join("lib/rustlib/src/rust"), remedy));
                let present = OptionFuture::from(located.as_ref().map(|(sources, _)| fs_err::tokio::try_exists(sources))).await.transpose()?.unwrap_or_default();
                let missing = located.as_ref().filter(|_| !present).map(|(sources, hint)| Row::new(["source map"]).value(format_args!("{sources} missing")).facts([hint]));
                let sources = located.zip(commit).filter(|_| present).map(|((sources, _), commit)| json!({ format!("{RUSTC}{commit}"): sources }));
                let quiet = |command| format!("script _ = lldb.debugger.GetCommandInterpreter().HandleCommand({}, lldb.SBCommandReturnObject())", Value::String(command));
                let commands = iter::chain([handled], listed.map(quiet)).collect_vec();
                (json!({ "preRunCommands": commands, "sourceLanguages": ["rust"], "relativePathBase": root, "sourceMap": sources }), missing)
            }
            Language::Extendscript => (json!({}), None),
        };
        let (transport, python) = match address {
            Some(address) => (Transport::Tcp(address), None),
            None => {
                let direct = |program: Utf8PathBuf| Invocation::new(program.as_str(), iter::empty::<&str>());
                let (invocation, server, report) = match start.language {
                    Language::Javascript => {
                        let server = self.program("js-debug").await?;
                        let invocation = Invocation::new(server.as_str(), ["0", Ipv4Addr::LOCALHOST.to_string().as_str()]);
                        let temporary = tempfile::Builder::new()
                            .prefix("derang-")
                            .tempdir_in(["TMPDIR", "TEMP"].iter().find_map(|name| self.variables.get(OsStr::new(name))).map_or_else(|| Path::new("/tmp"), Path::new))?;
                        self.variables.insert("TMPDIR".into(), temporary.path().into());
                        (invocation, Some(("Debug server listening at ", temporary)), None)
                    }
                    Language::Python => {
                        let Debugpy { python, version: (major, minor), .. } = self.debugpy(interpreter).await?;
                        let row = interpreter.map(|found| Row::new(["python"]).value(found).facts([format_args!("{major}.{minor}")]));
                        (Invocation::new(python.as_str(), ["-m", "debugpy.adapter"]), None, row)
                    }
                    Language::Dotnet => {
                        let limit = HANDSHAKE.as_millis().to_string();
                        self.variables.extend(["DNCDBG_STARTUP_TIMEOUT", "DNCDBG_DAP_REQUEST_TIMEOUT"].map(|name| (name.into(), limit.clone().into())));
                        (direct(self.program("dncdbg").await?), None, None)
                    }
                    Language::Cpp => {
                        let selected = self.program("lldb-dap").await.map(direct);
                        let invocation = cfg_select! {
                            target_os = "macos" => match selected {
                                Err(DerangError::Fault(Fault::Missing { source: which::Error::CannotFindBinaryPath, .. })) => Ok(Invocation::new("xcrun", ["lldb-dap"])),
                                selected => selected,
                            },
                            _ => selected,
                        }?;
                        (invocation, None, None)
                    }
                    Language::Swift => (Invocation::new("xcrun", ["lldb-dap"]), None, None),
                    Language::Rust => (direct(self.program("codelldb").await?), None, None),
                    Language::Extendscript => {
                        let codes = CODE.iter().format_with(", ", |code, write| write(&format_args!("'{code}'")));
                        let urls = format!("[{codes}].map((code) => $.NSWorkspace.sharedWorkspace.URLForApplicationWithBundleIdentifier(code))");
                        let bundle = format!("{urls}.filter((url) => !url.isNil()).map((url) => $.NSBundle.bundleWithURL(url))[0]");
                        let plugin = "bundle.privateFrameworksURL.URLByAppendingPathComponent(`${bundle.executableURL.lastPathComponent.js} Helper (Plugin).app`)";
                        let script = format!("ObjC.import('AppKit'); const bundle = {bundle}; bundle ? $.NSBundle.bundleWithURL({plugin}).executablePath.js : ''");
                        let found = Invocation::new("osascript", ["-l", "JavaScript", "-e", script.as_str()]).run(&self).await?;
                        let helper = Some(found).filter(|found| !found.is_empty()).ok_or(Fault::Helper)?;
                        self.variables.contains_key(OsStr::new("EXTENDSCRIPT_DEBUG")).ok_or_else(|| Fault::Environment { name: "EXTENDSCRIPT_DEBUG", folder: self.folder.clone() })?;
                        self.variables.insert("ELECTRON_RUN_AS_NODE".into(), "1".into());
                        self.folder = env!("CARGO_MANIFEST_DIR").into();
                        let started = "import('@rasm/extendscript/debug-adapter').then(({ ExtendScriptDebugSession }) => ExtendScriptDebugSession.start())";
                        (Invocation::new(&helper, ["-e", started]), None, None)
                    }
                };
                (Transport::Process { invocation, server }, report)
            }
        };
        let configuration = merge(base, &[json!({ "type": profile.kind, profile.entry: start.stop_on_entry }), document, Value::Object(start.settings.clone())]);
        Ok((Adapter { language: start.language, transport, environment: self, root, release: None, rows: iter::chain(missing, python).collect() }, configuration))
    }
}

#[cfg(target_os = "macos")]
impl Signing {
    #[expect(unsafe_code, reason = "Security.framework returns retained signing information as raw pointers and CF dictionaries")]
    fn of(program: &Utf8Path) -> Option<Self> {
        let url = CFURL::from_file_path(program)?;
        let (mut code, mut information) = (ptr::null(), ptr::null());
        unsafe { SecStaticCode::create_with_path(&url, SecCSFlags::DefaultFlags, NonNull::from(&mut code)) };
        let code = unsafe { CFRetained::from_raw(NonNull::new(code.cast_mut())?) };
        unsafe { SecCode::copy_signing_information(&code, SecCSFlags::from_bits_retain(kSecCSRequirementInformation), NonNull::from(&mut information)) };
        let information = unsafe { CFRetained::<CFDictionary>::from_raw(NonNull::new(information.cast_mut())?) };
        let entries = unsafe { information.cast_unchecked::<CFString, CFType>() };
        let platform = entries.get(unsafe { kSecCodeInfoPlatformIdentifier });
        let flags = entries.get(unsafe { kSecCodeInfoFlags }).and_then(|flags| flags.downcast_ref::<CFNumber>()?.as_i32());
        let hardened = flags.is_some_and(|flags| SecCodeSignatureFlags::from_bits_retain(flags.cast_unsigned()).contains(SecCodeSignatureFlags::Runtime));
        let entitlements = entries.get(unsafe { kSecCodeInfoEntitlementsDict });
        let granted =
            entitlements.and_then(|held| unsafe { held.downcast_ref::<CFDictionary>()?.cast_unchecked::<CFString, CFType>() }.get(&CFString::from_static_str("com.apple.security.get-task-allow")));
        let allowed = granted.and_then(|granted| granted.downcast_ref::<CFBoolean>().map(CFBoolean::as_bool));
        platform.map(|_| Self::Platform).or_else(|| (hardened && allowed != Some(true)).then_some(Self::Hardened))
    }
}

impl ProcessObservation {
    pub(crate) async fn refresh(self) -> Result<Option<Self>, DerangError> { Ok(TargetProcess::observe(self.pid).await?.filter(|current| current.started == self.started)) }

    #[cfg(unix)]
    pub(crate) async fn continued(self) -> Result<Result<Option<Self>, DerangError>, DerangError> {
        kill(unistd::Pid::from_raw(self.pid.cast_signed()), Signal::SIGCONT).map_err(|source| Fault::Signal { signal: Signal::SIGCONT, pid: self.pid, source })?;
        Ok(self.refresh().await)
    }
}

impl TargetProcess {
    async fn read(pid: u32) -> Result<Self, DerangError> {
        let refresh = ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always).with_environ(UpdateKind::Always).with_exe(UpdateKind::Always).with_cmd(UpdateKind::Always);
        let system = processes(vec![Pid::from_u32(pid)], refresh).await?;
        let process = system.process(Pid::from_u32(pid)).filter(|process| process.status() != ProcessStatus::Dead).ok_or(Fault::Gone { pid })?;
        let variable = |name: &str| process.environ().iter().find_map(|entry| entry.to_str()?.strip_prefix(name)?.strip_prefix('='));
        let disabling = ["DOTNET_EnableDiagnostics", "DOTNET_EnableDiagnostics_Debugger", "COMPlus_EnableDiagnostics", "COMPlus_EnableDiagnostics_Debugger"];
        let owned = |path: Option<&Path>| path.and_then(Utf8Path::from_path).map(Utf8Path::to_owned);
        Ok(Self {
            pid,
            folder: owned(process.cwd()),
            executable: owned(process.exe()),
            arguments: process.cmd().to_vec(),
            temporary: variable("TMPDIR").unwrap_or("/tmp/").into(),
            node_options: variable("NODE_OPTIONS").map(str::to_owned),
            suspended: variable("DOTNET_DefaultDiagnosticPortSuspend") == Some("1"),
            disabled: disabling.into_iter().find(|name| variable(name) == Some("0")),
        })
    }

    pub(crate) async fn observe(pid: u32) -> Result<Option<ProcessObservation>, DerangError> {
        let system = processes(vec![Pid::from_u32(pid)], ProcessRefreshKind::nothing()).await?;
        Ok(system.process(Pid::from_u32(pid)).and_then(|process| {
            let liveness = match process.status() {
                ProcessStatus::Stop | ProcessStatus::Tracing | ProcessStatus::Suspended => Some(Liveness::Stopped),
                ProcessStatus::Zombie | ProcessStatus::Dead => None,
                ProcessStatus::Run
                | ProcessStatus::Waking
                | ProcessStatus::Idle
                | ProcessStatus::Sleep
                | ProcessStatus::Wakekill
                | ProcessStatus::Parked
                | ProcessStatus::LockBlocked
                | ProcessStatus::UninterruptibleDiskSleep
                | ProcessStatus::Unknown(_) => Some(Liveness::Running),
            };
            liveness.map(|liveness| ProcessObservation { pid, started: process.start_time(), liveness })
        }))
    }

    async fn debugger_pipe(&self) -> Result<Option<&Utf8Path>, DerangError> {
        let prefix = format!("clr-debug-pipe-{}-", self.pid);
        let listing = match OptionFuture::from((!self.suspended).then(|| fs_err::tokio::read_dir(&self.temporary))).await {
            Some(Err(error)) if error.kind() == io::ErrorKind::NotFound => Ok(Some(None)),
            opened => opened.transpose().map(|listed| listed.map(Some)),
        }?;
        let suspended = listing.is_none();
        let names = stream::iter(listing.flatten()).flat_map(|mut entries| stream::poll_fn(move |context| entries.poll_next_entry(context).map(Result::transpose)));
        let matched = pin!(names.try_filter(|entry| { ready(entry.file_name().as_encoded_bytes().starts_with(prefix.as_bytes()),) })).try_next().await?.is_some();
        Ok((suspended || matched).then_some(self.temporary.as_path()))
    }

    async fn debugpy(&self, environment: &Environment, children: bool) -> Result<SocketAddr, DerangError> {
        const INJECTED: Duration = Duration::from_secs(10);
        let inject = async {
            let refused = |cause| DerangError::from(Fault::Debugpy { pid: self.pid, cause });
            let python = self.executable.as_deref().ok_or_else(|| refused(DebugpyFailure::Unread))?;
            search_image(python, |image| imports_or_exports(image, PYTHON_MAIN)).await?.ok_or_else(|| refused(DebugpyFailure::Embedded(python.to_owned())))?;
            let Debugpy { version, site, .. } = environment.debugpy(Some(python)).await?;
            let held = tempfile::Builder::new().prefix("derang-").tempdir_in(&self.temporary)?;
            let folder = Utf8PathBuf::try_from(held.path().to_owned()).map_err(FromPathBufError::into_io_error)?;
            let script = folder.join("inject.py");
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
            let injected = json!({ "site": site, "host": Ipv4Addr::LOCALHOST, "answer": listener.local_addr()?.port(), "folder": folder, "children": children });
            fs_err::tokio::write(&script, format!("{}inject(**json.loads({}))\n", include_str!("inject.py"), Value::String(injected.to_string()))).await?;
            let executed = "import sys; sys.remote_exec(int(sys.argv[1]), sys.argv[2])";
            let remote = Invocation::new("sudo", ["-n", python.as_str(), "-c", executed, self.pid.format_into(&mut fmt::NumBuffer::new()), script.as_str()]);
            let Output { status, stderr, .. } = remote.output(environment).await?;
            status.success().ok_or_else(|| {
                let arguments = self.arguments.iter().skip(1).cloned().collect();
                refused(DebugpyFailure::Remote { stderr, executable: python.to_owned(), debugpy: site.join("debugpy"), arguments })
            })?;
            drop(held.keep());
            let answered = async {
                let (mut stream, _) = listener.accept().await?;
                let mut text = String::new();
                stream.read_to_string(&mut text).await.map(|_| text)
            };
            let waited = time::timeout(INJECTED, answered).await;
            let text = waited.map_err(|time::error::Elapsed { .. }| refused(DebugpyFailure::Blocked { pid: self.pid, executable: python.to_owned(), version, limit: INJECTED }))??;
            match remote.decode(&folder, &text)? {
                InjectionAnswer::Listening(host, port) => Ok(SocketAddr::new(host, port)),
                InjectionAnswer::Listened => self.find_adapter().await?.ok_or_else(|| refused(DebugpyFailure::Unserved)),
                InjectionAnswer::Refused(refusal) => Err(Fault::Injection { pid: self.pid, refusal }.into()),
            }
        };
        self.find_adapter().await?.map_or_else(|| inject.left_future(), |address| ready(Ok(address)).right_future()).await
    }

    async fn find_adapter(&self) -> Result<Option<SocketAddr>, DerangError> {
        let held = tcp_sockets().await?.into_iter().flat_map(|(pids, tcp)| pids.into_iter().map(move |pid| (pid, tcp.clone()))).collect_vec();
        let local = |tcp: &TcpSocketInfo| SocketAddr::new(tcp.local_addr, tcp.local_port);
        let remote = |tcp: &TcpSocketInfo| SocketAddr::new(tcp.remote_addr, tcp.remote_port);
        let peers =
            held.iter().filter(|(pid, tcp)| *pid == self.pid && tcp.state == TcpState::Established && tcp.remote_addr.is_loopback()).map(|(_, tcp)| (remote(tcp), local(tcp))).collect::<BTreeSet<_>>();
        let adapters =
            held.iter().filter(|(_, tcp)| tcp.state == TcpState::Established && peers.contains(&(local(tcp), remote(tcp)))).map(|(pid, tcp)| (Pid::from_u32(*pid), local(tcp))).collect_vec();
        let system = processes(adapters.iter().map(|(pid, _)| *pid).collect(), ProcessRefreshKind::nothing().with_cmd(UpdateKind::Always)).await?;
        let serving = adapters
            .into_iter()
            .filter_map(|(pid, server)| match system.process(pid)?.cmd() {
                [_, package, flag, ..] => (flag == "--for-server" && Path::new(package).ends_with("debugpy/adapter")).then_some((pid.as_u32(), server)),
                [] | [_] | [_, _] => None,
            })
            .collect::<BTreeMap<_, _>>();
        Ok(held.iter().filter(|(_, tcp)| tcp.state == TcpState::Listen).find_map(|(pid, tcp)| serving.get(pid).filter(|&&server| server != local(tcp)).map(|_| local(tcp))))
    }

    async fn listeners(&self) -> Result<BTreeSet<SocketAddr>, DerangError> {
        let local = |tcp: TcpSocketInfo| {
            let address = match tcp.local_addr {
                IpAddr::V4(address) if address.is_unspecified() => Ipv4Addr::LOCALHOST.into(),
                IpAddr::V6(address) if address.is_unspecified() => Ipv6Addr::LOCALHOST.into(),
                address => address,
            };
            (tcp.state == TcpState::Listen && address.is_loopback()).then(|| SocketAddr::new(address, tcp.local_port))
        };
        let (owned, foreign): (BTreeSet<_>, BTreeSet<_>) = tcp_sockets().await?.into_iter().filter_map(|(pids, tcp)| Some((local(tcp)?, pids))).partition_map(|(address, pids)| match &pids {
            [pid] if *pid == self.pid => Either::Left(address),
            _ => Either::Right(address),
        });
        Ok(&owned - &foreign)
    }

    async fn inspector(&self, client: &Client, existing: &BTreeSet<SocketAddr>, environment: &Environment) -> Result<SocketAddr, DerangError> {
        const OPENED: Duration = Duration::from_secs(5);
        let refused = |cause| DerangError::from(Fault::Inspector { pid: self.pid, cause });
        let disabled = |argument: &OsStr| matches!(argument.to_str(), Some("--disable-sigusr1" | "--disable_sigusr1"));
        let options = self.node_options.iter().flat_map(|options| options.split_ascii_whitespace()).map(|option| OsStr::new(option.trim_matches('"')));
        (!self.arguments.iter().map(OsString::as_os_str).chain(options).any(disabled)).ok_or_else(|| refused(InspectorFailure::Disabled))?;
        let executable = self.executable.as_deref().ok_or_else(|| refused(InspectorFailure::Executable))?;
        search_image(executable, |image| imports_or_exports(image, NODE_START)).await?.ok_or_else(|| refused(InspectorFailure::Executable))?;
        Invocation::new("node", ["-e", format!("process._debugProcess({})", self.pid).as_str()]).run(environment).await?;
        let probes = IntervalStream::new(time::interval(Duration::from_millis(100))).then(async |_| {
            let added = &self.listeners().await? - existing;
            Ok::<_, DerangError>(Self::inspection(client, added.into_iter()).await)
        });
        let opened = time::timeout(OPENED, pin!(probes.try_filter_map(|found| ready(Ok(found)))).try_next()).await.ok().transpose()?.flatten();
        opened.ok_or_else(|| refused(InspectorFailure::Unanswered { limit: OPENED }))
    }

    async fn inspection(client: &Client, addresses: impl Iterator<Item = SocketAddr>) -> Option<SocketAddr> {
        let discover = async |address: SocketAddr| -> Result<Option<SocketAddr>, reqwest::Error> {
            let targets = client.get(format!("http://{address}/json/list")).send().await?.error_for_status()?.json::<Vec<InspectorTarget>>().await?;
            Ok(targets.iter().any(|target| matches!(target, InspectorTarget::Node)).then_some(address))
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
    pub(crate) async fn for_launch(start: &Start<Target>, launch: &Launch, caller: &Utf8Path, places: &[SourcePath]) -> Result<(Self, Value), DerangError> {
        let Launch { program: target, args, env, python } = launch;
        let base = start.cwd.as_deref().unwrap_or(caller);
        let (program, module, arguments, folder) = match target {
            LaunchTarget::Program(program) => (Some(program.as_path()), None, args.clone(), program.parent().map(Utf8Path::to_owned)),
            LaunchTarget::Module(module) => (None, Some(module.as_str()), args.clone(), None),
            LaunchTarget::Test(test) => {
                let file = base.join(test.split_once("::").map_or(test.as_str(), |(file, _)| file));
                let folder = file.parent().unwrap_or(base);
                let arguments = iter::chain([base.join(test).into_string(), "-x".to_owned()], args.iter().cloned()).collect();
                (None, Some("pytest"), arguments, Some(find_ancestor(folder, "pyproject.toml").await?.unwrap_or_else(|| folder.to_owned())))
            }
            LaunchTarget::Url(_) => (None, None, args.clone(), None),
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
        let request = match (finding, inline, environment.variables.get(OsStr::new("UV_PROJECT_ENVIRONMENT"))) {
            (false, ..) => None,
            (true, Some(inline), _) => {
                let locked = fs_err::tokio::try_exists(inline.with_added_extension("lock")).await?.then_some("--locked");
                Invocation::new("uv", iter::chain(["sync", "--script", inline.as_str()], locked)).run(&environment).await?;
                Some([Some(Cow::Borrowed("--script")), Some(Cow::Borrowed(inline.as_str()))])
            }
            (true, None, Some(directory)) => {
                let directory = Utf8PathBuf::try_from(Path::new(directory).to_owned()).map_err(FromPathBufError::into_io_error)?;
                let installation = if directory.is_relative() { Utf8PathBuf::from(Invocation::new("uv", ["workspace", "dir"]).run(&environment).await?).join(directory) } else { directory };
                Some([Some(Cow::Owned(installation.into_string())), None])
            }
            (true, None, None) => Some([None, None]),
        };
        let finder = request.map(|request| Invocation::new("uv", iter::chain([Cow::Borrowed("python"), Cow::Borrowed("find")], request.into_iter().flatten())));
        let discovered = OptionFuture::from(finder.as_ref().map(|finder| finder.run(&environment))).await.transpose()?;
        let interpreter = selected.map(Utf8Path::to_owned).or_else(|| discovered.map(Utf8PathBuf::from));
        let interpreters = interpreter.as_ref().map(|found| [found]);
        let launched = json!({ "request": "launch", "program": program, "module": module, "args": arguments, "cwd": environment.folder, "env": env, "python": interpreters });
        environment.adapter(start, places, interpreter.as_deref(), program, None, merge(specific, &[launched])).await
    }

    pub(crate) async fn for_attach(
        start: &Start<Target>,
        target: &AttachTarget,
        caller: &Utf8Path,
        tracker: &TaskTracker,
        spawned: &TaskTracker,
        tools: &uxp::DeveloperTools,
    ) -> Result<(Self, Value), DerangError> {
        let (folder, binary, process) = match target {
            AttachTarget::Pid(pid) => {
                let process = TargetProcess::read(*pid).await?;
                (process.folder.clone(), process.executable.clone(), Some(process))
            }
            AttachTarget::Wait(program) | AttachTarget::Core { program, .. } => (program.parent().map(Utf8Path::to_owned), Some(program.clone()), None),
            AttachTarget::Uxp(built) => {
                let folder = match uxp::script_host(built) {
                    uxp::Entry::Script { folder, .. } => folder,
                    uxp::Entry::Plugin => built.clone(),
                };
                (Some(folder), None, None)
            }
            AttachTarget::Address(_) | AttachTarget::Websocket(_) | AttachTarget::Specifier(_) => (None, None, None),
        };
        let mut environment = Environment::of(start.cwd.clone().or(folder), caller).await?;
        let (language, native, running) = (start.language, start.language.profile().native, !start.stop_on_entry);
        let inspected = |address: SocketAddr| json!({ "continueOnAttach": running, "address": address.ip(), "port": address.port() });
        let connected = |address: SocketAddr| json!({ "connect": { "host": address.ip(), "port": address.port() }, "pathMappings": [{ "localRoot": "/", "remoteRoot": "/" }] });
        let (address, release, specific) = match (target, &process) {
            (AttachTarget::Pid(_), Some(process)) if language == Language::Javascript => {
                let client = Client::builder().no_proxy().redirect(redirect::Policy::none()).timeout(Duration::from_millis(250)).build().map_err(io::Error::other)?;
                let existing = process.listeners().await?;
                let (address, release) = match TargetProcess::inspection(&client, existing.iter().copied()).await {
                    Some(address) => (address, None),
                    None => (process.inspector(&client, &existing, &environment).await?, Some("setImmediate(() => process.getBuiltinModule('node:inspector').close())")),
                };
                Ok((None, release, inspected(address)))
            }
            (AttachTarget::Websocket(opened), _) if language == Language::Javascript => Ok((None, None, json!({ "continueOnAttach": running, "websocketAddress": opened }))),
            (AttachTarget::Uxp(target), _) if language == Language::Javascript => {
                let (notify, opened) = oneshot::channel();
                tracker.spawn(spawned.track_future(uxp::attach(target.clone(), tools.clone(), notify)));
                let served = opened.await.map_err(|oneshot::error::RecvError { .. }| uxp::UxpError::Closed).flatten().map_err(Fault::from)?;
                Ok((None, None, json!({ "continueOnAttach": running, "websocketAddress": format!("ws://{served}") })))
            }
            (AttachTarget::Address(address), _) if language == Language::Javascript => Ok((None, None, inspected(*address))),
            (AttachTarget::Pid(_), Some(process)) if language == Language::Python => {
                let address = process.debugpy(&environment, start.children).await?;
                Ok((Some(address), None, connected(address)))
            }
            (AttachTarget::Address(address), _) if language == Language::Python => Ok((Some(*address), None, connected(*address))),
            (AttachTarget::Address(address), _) if native => Ok((Some(*address), None, json!({}))),
            (AttachTarget::Pid(pid), Some(process)) if language == Language::Dotnet => {
                let unpiped = || Fault::Pipe { pid: *pid, folder: process.temporary.clone(), disabled: process.disabled };
                environment.variables.insert("TMPDIR".into(), process.debugger_pipe().await?.ok_or_else(unpiped)?.as_os_str().into());
                Ok((None, None, json!({ "processId": pid })))
            }
            (AttachTarget::Pid(pid), _) if native => Ok((None, None, json!({ "pid": pid }))),
            (AttachTarget::Wait(program), _) if native => Ok((None, None, json!({ "program": program, "waitFor": true }))),
            (AttachTarget::Core { core, program }, _) if language == Language::Rust =>
                Ok((None, None, json!({ "targetCreateCommands": [format!("target create --core {core:?} {program:?}")], "processCreateCommands": [] }))),
            (AttachTarget::Core { core, program }, _) if native => Ok((None, None, json!({ "coreFile": core, "program": program }))),
            (AttachTarget::Specifier(specifier), _) if language == Language::Extendscript => Ok((None, None, json!({ "specifier": specifier }))),
            (
                unattached @ (AttachTarget::Pid(_)
                | AttachTarget::Address(_)
                | AttachTarget::Websocket(_)
                | AttachTarget::Uxp(_)
                | AttachTarget::Specifier(_)
                | AttachTarget::Wait(_)
                | AttachTarget::Core { .. }),
                _,
            ) => Err(Fault::Unsupported { language, target: unattached.into() }),
        }?;
        let (adapter, configuration) = environment.adapter(start, &[], None, binary.as_deref(), address, merge(specific, &[json!({ "request": "attach" })])).await?;
        Ok((Self { release, ..adapter }, configuration))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn find_ancestor(folder: &Utf8Path, marker: &str) -> Result<Option<Utf8PathBuf>, DerangError> {
    let probes = stream::iter(folder.ancestors()).then(async |ancestor| fs_err::tokio::try_exists(ancestor.join(marker)).await.map(|found| found.then(|| ancestor.to_owned())));
    Ok(pin!(probes.try_filter_map(|found| ready(Ok(found)))).try_next().await?)
}

async fn search_image<T>(
    executable: &Utf8Path,
    read: impl for<'data> Fn(&object::File<'data, ReadCacheRange<'data, fs::File>>) -> object::Result<Option<T>> + Send + 'static,
) -> Result<Option<T>, DerangError>
where
    T: Send + 'static,
{
    let executable = executable.to_owned();
    let parsed = task::spawn_blocking(move || {
        let image = cfg_select! {
            target_os = "macos" => CFURL::from_directory_path(&executable)
                .filter(|_| executable.is_dir())
                .and_then(|url| CFBundle::new(None, Some(&url))?.executable_url()?.absolute_url()?.to_file_path())
                .unwrap_or_else(|| executable.clone().into()),
            _ => executable.as_std_path(),
        };
        let file = fs_err::File::open(image)?;
        let size = file.metadata()?.len();
        let cache = ReadCache::new(file.into_file());
        let kind = FileKind::parse(&cache).inspect_err(|error| tracing::trace!({ EXCEPTION_MESSAGE } = %Report::new(error), "executable holds no object file")).ok();
        let unreadable = |source| DerangError::from(Fault::Object { program: executable.clone(), source });
        let layout = match kind {
            Some(FileKind::MachOFat32) => MachOFatFile32::parse(&cache).map(|fat| fat.arches().iter().map(FatArch::file_range).collect_vec()),
            Some(FileKind::MachOFat64) => MachOFatFile64::parse(&cache).map(|fat| fat.arches().iter().map(FatArch::file_range).collect_vec()),
            Some(_) => Ok(vec![(0, size)]),
            None => Ok(Vec::new()),
        };
        let images = layout.map_err(unreadable)?.into_iter().map(|(offset, length)| object::File::parse(cache.range(offset, length)));
        images.map(|parsed| read(&parsed?)).process_results(|mut slices| slices.find_map(identity)).map_err(unreadable)
    });
    parsed.await.unwrap_or_else(|joined| panic::resume_unwind(joined.into_panic()))
}

fn imports_or_exports<'data>(image: &object::File<'data, ReadCacheRange<'data, fs::File>>, symbol: &[u8]) -> object::Result<Option<()>> {
    let name = match image.format() {
        BinaryFormat::MachO => Cow::Owned([b"_".as_slice(), symbol].concat()),
        _ => Cow::Borrowed(symbol),
    };
    let exported = image.exports()?.map_ok(|export| export.name() == NameOrOrdinal::Name(&name));
    let imported = image.imports()?.map_ok(|import| import.name() == NameOrOrdinal::Name(&name));
    iter::chain(exported, imported).process_results(|mut named| named.any(identity).then_some(()))
}

fn rustc_commit<'data>(image: &object::File<'data, ReadCacheRange<'data, fs::File>>) -> object::Result<Option<String>> {
    let constants = image.sections().filter(|section| matches!(section.kind(), SectionKind::ReadOnlyData | SectionKind::ReadOnlyString));
    let commits = constants.map(|section| {
        let bytes = section.data()?;
        let hashes = memmem::find_iter(bytes, RUSTC).filter_map(|at| bytes.get(at.strict_add(RUSTC.len())..)?.get(..40));
        Ok::<_, object::Error>(hashes.filter(|hash| hash.iter().all(u8::is_ascii_hexdigit)).map(|hash| String::from_utf8_lossy(hash).into_owned()).next())
    });
    commits.process_results(|mut found| found.find_map(identity))
}

async fn processes(pids: Vec<Pid>, refresh: ProcessRefreshKind) -> Result<System, DerangError> {
    let refreshed = task::spawn_blocking(move || {
        let mut system = System::new().map_err(io::Error::other)?;
        system.refresh_processes_specifics(ProcessesToUpdate::Some(&pids), true, refresh);
        Ok::<_, io::Error>(system)
    });
    Ok(refreshed.await.unwrap_or_else(|joined| panic::resume_unwind(joined.into_panic()))?)
}

async fn tcp_sockets() -> Result<Vec<(Vec<u32>, TcpSocketInfo)>, DerangError> {
    let listed = task::spawn_blocking(|| {
        let listed = netstat2::iterate_sockets_info(AddressFamilyFlags::IPV4 | AddressFamilyFlags::IPV6, ProtocolFlags::TCP).map_err(io::Error::other)?;
        let read = listed.filter_map(|socket| socket.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "socket closed while read")).ok());
        let tcp = read.filter_map(|socket| match socket.protocol_socket_info {
            ProtocolSocketInfo::Tcp(tcp) => Some((socket.associated_pids, tcp)),
            ProtocolSocketInfo::Udp(_) => None,
        });
        Ok::<_, io::Error>(tcp.collect())
    });
    Ok(listed.await.unwrap_or_else(|joined| panic::resume_unwind(joined.into_panic()))?)
}

fn merge(mut document: Value, patches: &[Value]) -> Value {
    patches.iter().for_each(|patch| json_patch::merge(&mut document, patch));
    document
}
