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
use std::path::{Path, PathBuf};
use std::process::{Output, Stdio};
use std::{env, fs, io};

use camino::{Utf8Path, Utf8PathBuf};
use dap_types::ExceptionBreakpointsFilter;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use gimli::{DwarfSections, EndianSlice, RunTimeEndian};
use itertools::{Either, Itertools as _};
use md5::{Digest as _, Md5};
use memchr::memmem;
use netstat2::{AddressFamilyFlags, ProtocolFlags, ProtocolSocketInfo, TcpSocketInfo, TcpState};
#[cfg(unix)]
use nix::sys::signal::{self, Signal};
#[cfg(unix)]
use nix::unistd;
#[cfg(target_os = "macos")]
use objc2_app_kit::NSWorkspace;
#[cfg(target_os = "macos")]
use objc2_core_foundation::{CFBoolean, CFDictionary, CFNumber, CFRetained, CFString, CFType, CFURL};
#[cfg(target_os = "macos")]
use objc2_foundation::{NSBundle, NSString, ns_string};
#[cfg(target_os = "macos")]
use objc2_security::{
    SecCSFlags, SecCode, SecCodeSignatureFlags, SecCopyErrorMessageString, SecStaticCode, kSecCSRequirementInformation, kSecCodeInfoEntitlementsDict, kSecCodeInfoFlags, kSecCodeInfoPlatformIdentifier,
};
use object::read::archive::ArchiveFile;
use object::read::macho::{FatArch, MachOFatFile32, MachOFatFile64};
use object::{BinaryFormat, FileKind, NameOrOrdinal, Object as _, ObjectSection as _, ReadCache, ReadCacheRange, ReadRef};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::Row;
use reqwest::{Client, Url, redirect};
use schemars::JsonSchema;
use serde::de::DeserializeOwned;
use serde::de::value::{self, MapDeserializer};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use sysinfo::{Pid, Process, ProcessRefreshKind, ProcessStatus, ProcessesToUpdate, System, UpdateKind};
use tempfile::TempDir;
use tokio::io::AsyncReadExt as _;
use tokio::net::TcpListener;
use tokio::process::Command;
use tokio::{task, time};

use crate::session::Place;
use crate::tools::{Attached, Launch, Launched, Opened, Start};
use crate::{DerangError, Fault, Retry};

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
    #[schemars(description = "C, C++, and Objective-C through lldb-dap from the program's and caller's PATH, else Xcode's through xcrun")]
    Cpp,
    #[schemars(description = "Rust through CodeLLDB, with the formatters and std sources of the toolchain that built the program")]
    Rust,
    #[schemars(description = "Swift through the lldb-dap Xcode selects")]
    Swift,
    #[schemars(description = "ExtendScript, and JavaScript or TypeScript lowered to it, in an Adobe host, through Adobe's ExtendScript debugger core")]
    Extendscript,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Feature {
    Native,
    Selection,
    Named,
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Step {
    Mise,
    Install,
    Bins,
    Dncdbg,
    Codelldb,
    Xcode,
    Uvx,
    Sync,
    Python,
    Remote,
    Toolchains,
    Rustc,
    Sysroot,
    Extendscript,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, strum::EnumString, strum::Display)]
pub(crate) enum Diagnostics {
    #[strum(serialize = "DOTNET_EnableDiagnostics")]
    Enabled,
    #[strum(serialize = "DOTNET_EnableDiagnostics_Debugger")]
    Debugger,
    #[strum(serialize = "COMPlus_EnableDiagnostics")]
    LegacyEnabled,
    #[strum(serialize = "COMPlus_EnableDiagnostics_Debugger")]
    LegacyDebugger,
}

#[derive(Debug, derive_more::Display)]
pub(crate) enum Unreachable {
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
        fmt::from_fn(|text| if *version >= (3, 15) { write!(text, " or {executable} -m profiling.sampling dump -a {pid}") } else { Ok(()) })
    )]
    Blocked { pid: u32, executable: Utf8PathBuf, version: (u8, u8), limit: Duration },
    #[display("its debugpy.listen port held at no socket it or its adapter owns")]
    Unserved,
}

#[derive(Debug, derive_more::Display)]
pub(crate) enum NodeActivation {
    #[display("SIGUSR1 activation disabled; restart it under --inspect=127.0.0.1:<port> on a free port, then attach by that address")]
    Disabled,
    #[display("its executable is not a recognized Node runtime")]
    Executable,
    #[display(
        "port {port} held by {}; restart it under --inspect=127.0.0.1:<port> on a free port, then attach by that address",
        fmt::from_fn(|text| match holders {
            [] => text.write_str("another user's process"),
            held => write!(text, "pid {}", held.iter().format(", ")),
        })
    )]
    Held { port: u16, holders: Vec<u32> },
}

#[cfg(target_os = "macos")]
#[derive(Debug, Clone, Copy, derive_more::Display)]
pub(crate) enum Signing {
    #[display("runs under the hardened runtime without the get-task-allow entitlement")]
    Hardened,
    #[display("is a platform binary, closed to debuggers under System Integrity Protection")]
    Platform,
}

#[cfg(target_os = "macos")]
impl Signing {
    pub(crate) async fn debuggable(program: Option<&Utf8Path>) -> Result<(), DerangError> {
        let Some(program) = program.map(Utf8Path::to_owned) else { return Ok(()) };
        let read = task::spawn_blocking(move || {
            let refused = |status| {
                let reason = unsafe { SecCopyErrorMessageString(status, ptr::null_mut()) };
                Fault::Signature { program: program.clone(), reason: reason.map_or_else(|| format!("OSStatus {status}"), |reason| reason.to_string()) }
            };
            let mut code = ptr::null();
            let created = CFURL::from_file_path(&program).map(|url| unsafe { SecStaticCode::create_with_path(&url, SecCSFlags::DefaultFlags, NonNull::from(&mut code)) });
            let code = match created {
                None | Some(objc2_security::errSecCSStaticCodeNotFound) => return Ok(()),
                Some(objc2_security::errSecSuccess) => unsafe { CFRetained::from_raw(NonNull::new_unchecked(code.cast_mut())) },
                Some(status) => return Err(refused(status)),
            };
            let mut information = ptr::null();
            let information = match unsafe { SecCode::copy_signing_information(&code, SecCSFlags::from_bits_retain(kSecCSRequirementInformation), NonNull::from(&mut information)) } {
                objc2_security::errSecSuccess => unsafe { CFRetained::<CFDictionary>::from_raw(NonNull::new_unchecked(information.cast_mut())) },
                status => return Err(refused(status)),
            };
            let entries = unsafe { information.cast_unchecked::<CFString, CFType>() };
            let platform = entries.get(unsafe { kSecCodeInfoPlatformIdentifier }).is_some();
            let flags = entries.get(unsafe { kSecCodeInfoFlags }).and_then(|flags| flags.downcast_ref::<CFNumber>()?.as_i32());
            let hardened = flags.is_some_and(|flags| SecCodeSignatureFlags::from_bits_retain(flags.cast_unsigned()).contains(SecCodeSignatureFlags::Runtime));
            let allowed = entries.get(unsafe { kSecCodeInfoEntitlementsDict }).and_then(|held| {
                let entitlements = unsafe { held.downcast_ref::<CFDictionary>()?.cast_unchecked::<CFString, CFType>() };
                entitlements.get(&CFString::from_static_str("com.apple.security.get-task-allow"))?.downcast_ref::<CFBoolean>().map(CFBoolean::as_bool)
            });
            match (platform, hardened && allowed != Some(true)) {
                (true, _) => Err(Fault::Signed { program, signing: Self::Platform }),
                (false, true) => Err(Fault::Signed { program, signing: Self::Hardened }),
                (false, false) => Ok(()),
            }
        });
        Ok(read.await.map_err(io::Error::from)??)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
enum Suspend {
    #[serde(rename = "1")]
    Held,
    #[serde(other)]
    Free,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const CODE: &str = "com.microsoft.VSCode";
pub(crate) const GRACE: Duration = Duration::from_secs(3);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(crate) struct Profile {
    pub(crate) kind: &'static str,
    pub(crate) console: &'static str = "",
    entry: &'static str = "stopOnEntry",
    process: &'static str = "pid",
    features: &'static [Feature] = &[],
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
pub(crate) enum Reach {
    Address(SocketAddr),
    Pipes(Invocation),
    #[display("{invocation}")]
    Announced {
        invocation: Invocation,
        announcement: &'static str,
        temporary: TempDir,
    },
}

#[derive(Debug)]
pub(crate) struct Adapter {
    pub(crate) language: Language,
    pub(crate) reach: Reach,
    pub(crate) environment: Environment,
    pub(crate) release: Option<&'static str>,
    pub(crate) rows: Vec<Row>,
}

#[derive(Debug, Clone)]
pub(crate) struct Target {
    pub(crate) pid: u32,
    folder: Option<Utf8PathBuf>,
    executable: Option<Utf8PathBuf>,
    arguments: Vec<OsString>,
    environ: Environ,
    disabled: Option<Diagnostics>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(default)]
struct Environ {
    #[serde(rename = "TMPDIR")]
    temporary: Utf8PathBuf,
    #[serde(rename = "DOTNET_DefaultDiagnosticPortSuspend")]
    suspend: Suspend,
    #[serde(rename = "NODE_OPTIONS")]
    node_options: String,
}

impl Default for Environ {
    fn default() -> Self { Self { temporary: Utf8PathBuf::from("/tmp/"), suspend: Suspend::Free, node_options: String::new() } }
}

#[derive(Debug, Default)]
struct Debugged {
    sources: BTreeMap<Utf8PathBuf, [u8; 16]>,
    objects: Vec<(Utf8PathBuf, Option<Vec<u8>>)>,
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

impl Language {
    pub(crate) const fn profile(self) -> Profile {
        match self {
            Self::Javascript => Profile { kind: "pwa-node", features: &[Feature::Delegated], .. },
            Self::Python => Profile { kind: "debugpy", features: &[Feature::Named, Feature::Tracer], .. },
            Self::Dotnet => Profile { kind: "coreclr", entry: "stopAtEntry", process: "processId", .. },
            Self::Cpp | Self::Swift => Profile { kind: "lldb-dap", console: "`", features: &[Feature::Native, Feature::Selection], .. },
            Self::Rust => Profile { kind: "lldb", features: &[Feature::Native, Feature::Selection], .. },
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
    fn invocation(self, program: Option<&Utf8Path>, extra: &[&str]) -> Invocation {
        let (name, fixed): (&str, &[&str]) = match self {
            Self::Mise => ("mise", &["env", "--json"]),
            Self::Install => ("mise", &["install"]),
            Self::Bins => ("mise", &["bin-paths"]),
            Self::Dncdbg => ("mise", &["x", r"github:viewizard/dncdbg[matching_regex=^dncdbg-[\d.]+-(linux|macos|windows)-(arm64|x64)\.(tar\.gz|zip)$]@latest", "--", "dncdbg"]),
            Self::Codelldb => ("mise", &["x", "github:vadimcn/codelldb[bin_path=extension/adapter,format=zip]@latest", "--", "codelldb"]),
            Self::Xcode => ("xcrun", &["lldb-dap"]),
            Self::Uvx => ("uvx", &[]),
            Self::Sync => ("uv", &["sync", "--script"]),
            Self::Python => ("uv", &["python", "find"]),
            Self::Remote => ("sudo", &["-n"]),
            Self::Toolchains => ("rustup", &["toolchain", "list", "--quiet"]),
            Self::Rustc => ("rustc", &["-vV"]),
            Self::Sysroot => ("rustc", &["--print", "sysroot"]),
            Self::Extendscript => ("node", &["--print", "require.resolve('@rasm/extendscript/debug-adapter', { paths: process.argv.slice(1) })"]),
        };
        Invocation::new(program.map_or_else(|| name.into(), Utf8Path::to_owned), iter::chain(fixed, extra))
    }
}

impl Invocation {
    fn new(program: Utf8PathBuf, arguments: impl IntoIterator<Item: fmt::Display>) -> Self { Self { program, arguments: arguments.into_iter().map(|argument| argument.to_string()).collect() } }

    async fn output(&self, folder: &Utf8Path, variables: &BTreeMap<OsString, OsString>) -> Result<Output, DerangError> {
        let mut command = Command::new(&self.program);
        command.args(&self.arguments).current_dir(folder).env_clear().envs(variables).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let failed = |source| Fault::Tool { invocation: self.clone(), folder: folder.to_owned(), source };
        let child = rasm_process::grouped(command, GRACE).spawn().map_err(failed)?;
        Ok(Box::into_pin(child.wait_with_output()).await.map_err(failed)?)
    }

    async fn run(&self, folder: &Utf8Path, variables: &BTreeMap<OsString, OsString>) -> Result<String, DerangError> {
        let output = self.output(folder, variables).await?;
        let text = |bytes: Vec<u8>| String::from_utf8_lossy_owned(bytes).trim().to_owned();
        output
            .status
            .success()
            .then(|| text(output.stdout))
            .ok_or_else(|| Fault::Exit { invocation: self.clone(), folder: folder.to_owned(), status: output.status, stderr: text(output.stderr) }.into())
    }

    fn decoded<T>(&self, folder: &Utf8Path, text: &str) -> Result<T, DerangError>
    where T: DeserializeOwned {
        serde_path_to_error::deserialize(&mut serde_json::Deserializer::from_str(text)).map_err(|source| Fault::Decoded { invocation: self.clone(), folder: folder.to_owned(), source }.into())
    }
}

impl Environment {
    pub(crate) async fn of(folder: Option<Utf8PathBuf>, caller: &Utf8Path) -> Result<Self, DerangError> {
        let server = env::vars_os().filter(|(name, _)| !["VIRTUAL_ENV", "CONDA_PREFIX"].map(OsStr::new).contains(&name.as_os_str())).collect::<BTreeMap<_, _>>();
        let mise = Step::Mise.invocation(None, &[]);
        let project = async |within: &Utf8Path| {
            let (program, search, cwd) = (mise.program.clone(), server.get(OsStr::new("PATH")).cloned(), within.to_owned());
            match task::spawn_blocking(move || which::which_in(program, search, cwd)).await.map_err(io::Error::from)? {
                Err(which::Error::CannotFindBinaryPath) => Ok(server.clone()),
                Err(source) => Err(Fault::Missing { name: "mise", folder: within.to_owned(), source: Some(source) }.into()),
                Ok(_) => {
                    let stated = mise.decoded::<BTreeMap<String, String>>(within, &mise.run(within, &server).await?)?;
                    Ok::<_, DerangError>(iter::chain(server.clone(), stated.into_iter().map(|(name, value)| (name.into(), value.into()))).collect::<BTreeMap<OsString, OsString>>())
                }
            }
        };
        let folder = folder.unwrap_or_else(|| caller.to_owned());
        let (own, theirs, marked) = tokio::join!(project(&folder), project(caller), holding(caller, ".git"));
        let (mut variables, theirs) = (own?, theirs?);
        let path = env::join_paths([&variables, &theirs].into_iter().filter_map(|held| held.get(OsStr::new("PATH"))).flat_map(env::split_paths))?;
        variables.insert("PATH".into(), path);
        Ok(Self { folder, variables, root: marked?.unwrap_or_else(|| caller.to_owned()) })
    }

    async fn executable(&self, name: &'static str) -> Result<Option<Utf8PathBuf>, DerangError> {
        let (search, folder) = (self.variables.get(OsStr::new("PATH")).cloned(), self.folder.clone());
        match task::spawn_blocking(move || which::which_in(name, search, folder)).await.map_err(io::Error::from)? {
            Ok(found) => Ok(Some(Utf8PathBuf::try_from(found)?)),
            Err(which::Error::CannotFindBinaryPath) => Ok(None),
            Err(source) => Err(Fault::Missing { name, folder: self.folder.clone(), source: Some(source) }.into()),
        }
    }

    async fn find(&self, name: &'static str) -> Result<Utf8PathBuf, DerangError> {
        self.executable(name).await?.ok_or_else(|| Fault::Missing { name, folder: self.folder.clone(), source: Some(which::Error::CannotFindBinaryPath) }.into())
    }

    async fn interpreter(&self, python: Option<&Utf8Path>, script: Option<&Utf8Path>) -> Result<Utf8PathBuf, DerangError> {
        let declared = match (python, script) {
            (Some(python), _) => return Ok(python.to_owned()),
            (None, Some(script)) => fs_err::tokio::read_to_string(script).await?.lines().any(|line| line.trim_end() == "# /// script").then_some(script),
            (None, None) => None,
        };
        if let Some(inline) = declared {
            let locked = fs_err::tokio::try_exists(inline.with_added_extension("lock")).await?.then_some("--locked");
            Step::Sync.invocation(None, &iter::chain(locked, [inline.as_str()]).collect_vec()).run(&self.folder, &self.variables).await?;
        }
        let project = self.variables.get(OsStr::new("UV_PROJECT_ENVIRONMENT")).map(|environment| environment.display().to_string());
        let request = match declared {
            Some(inline) => vec!["--script", inline.as_str()],
            None => project.iter().map(String::as_str).collect(),
        };
        Ok(Step::Python.invocation(None, &request).run(&self.folder, &self.variables).await?.into())
    }

    async fn adapter(
        &mut self,
        language: Language,
        address: Option<SocketAddr>,
        interpreter: Option<&Utf8Path>,
        binary: Option<&Utf8Path>,
        root: Option<&Utf8Path>,
    ) -> Result<(Reach, Value, Vec<Row>), DerangError> {
        let reach = match (language, address) {
            (Language::Python | Language::Cpp | Language::Rust | Language::Swift, Some(address)) => Reach::Address(address),
            (Language::Javascript, _) => {
                let spec = "github:microsoft/vscode-js-debug[asset_pattern=js-debug-dap-*.tar.gz,bin_path=js-debug/src]@latest";
                Step::Install.invocation(None, &[spec]).run(&self.folder, &self.variables).await?;
                let server = Utf8PathBuf::from(Step::Bins.invocation(None, &[spec]).run(&self.folder, &self.variables).await?).join("dapDebugServer.js");
                let loopback = Ipv4Addr::LOCALHOST.to_string();
                let invocation = Invocation::new(self.find("node").await?, ["--disable-warning=DEP0169", server.as_str(), "0", loopback.as_str()]);
                let base = self.variables.get(OsStr::new("TMPDIR")).map_or_else(|| Environ::default().temporary.into_std_path_buf(), PathBuf::from);
                let temporary = tempfile::Builder::new().prefix("derang-").tempdir_in(base)?;
                self.variables.insert("TMPDIR".into(), temporary.path().into());
                Reach::Announced { invocation, announcement: "Debug server listening at ", temporary }
            }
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
                let adapter = Step::Extendscript.invocation(Some(&self.find("node").await?), &bases).run(&self.folder, &self.variables).await?;
                Reach::Pipes(Invocation::new(helper.ok_or(Fault::Helper)?.into(), [adapter]))
            }
            (Language::Python, None) => {
                let pinned = interpreter.map(|python| ["--python", python.as_str()]).into_iter().flatten();
                Reach::Pipes(Step::Uvx.invocation(None, &iter::chain(pinned, ["--from", "debugpy", "debugpy-adapter"]).collect_vec()))
            }
            (Language::Dotnet, _) => Reach::Pipes(Step::Dncdbg.invocation(None, &[])),
            (Language::Cpp, None) => match self.executable("lldb-dap").await? {
                Some(found) => Reach::Pipes(Invocation::new(found, iter::empty::<&str>())),
                None => Reach::Pipes(Step::Xcode.invocation(None, &[])),
            },
            (Language::Swift, None) => Reach::Pipes(Step::Xcode.invocation(None, &[])),
            (Language::Rust, None) => Reach::Pipes(Step::Codelldb.invocation(None, &[])),
        };
        let handled = "process handle SIGUSR1 -p true -s false -n false";
        let (specific, rows) = match language {
            Language::Javascript => (json!({ "pauseForSourceMap": true }), Vec::new()),
            Language::Python => {
                let presented = json!({ "class": "inline", "function": "inline", "protected": "inline", "special": "group" });
                (json!({ "python": interpreter.map(|python| [python]), "variablePresentation": presented }), Vec::new())
            }
            Language::Dotnet => (json!({ "sourceFileMap": root.map(|root| json!({ "/_": root })) }), Vec::new()),
            Language::Cpp | Language::Swift => (json!({ "preRunCommands": [format!("?{handled}")], "sourceMap": root.map(|root| [[".", root.as_str()]]) }), Vec::new()),
            Language::Rust => {
                let (toolchain, rows) = self.toolchain(binary, root).await?;
                (merged(json!({ "preRunCommands": [handled] }), [toolchain]), rows)
            }
            Language::Extendscript => (json!({}), Vec::new()),
        };
        Ok((reach, merged(json!({ "type": language.profile().kind }), [specific]), rows))
    }

    async fn toolchain(&mut self, binary: Option<&Utf8Path>, root: Option<&Utf8Path>) -> Result<(Value, Vec<Row>), DerangError> {
        let marker = "/rustc/";
        let base = json!({ "sourceLanguages": ["rust"], "relativePathBase": root });
        let scanned = binary.map(Utf8Path::to_owned);
        let commit = task::spawn_blocking(move || {
            let Some(path) = scanned else { return Ok(None) };
            let bytes = fs_err::read(&path)?;
            let hash = memmem::find_iter(&bytes, marker).find_map(|at| bytes.get(at + marker.len()..)?.get(..40).filter(|hash| hash.iter().all(u8::is_ascii_hexdigit)));
            Ok::<_, io::Error>(hash.map(|hash| String::from_utf8_lossy(hash).into_owned()))
        });
        let (commit, rustup) = (commit.await.map_err(io::Error::from)??, self.executable("rustup").await?);
        let Some((commit, _)) = commit.zip(rustup) else { return Ok((base, Vec::new())) };
        let listed = Step::Toolchains.invocation(None, &[]).run(&self.folder, &self.variables).await?;
        let pinned = |toolchain: &str| iter::chain(self.variables.clone(), [(OsString::from("RUSTUP_TOOLCHAIN"), OsString::from(toolchain))]).collect::<BTreeMap<_, _>>();
        let candidates = stream::iter(listed.lines()).then(async |toolchain| {
            let described = Step::Rustc.invocation(None, &[]).run(&self.folder, &pinned(toolchain)).await?;
            Ok::<_, DerangError>(described.lines().any(|line| line.strip_prefix("commit-hash: ") == Some(commit.as_str())).then_some(toolchain))
        });
        let Some(toolchain) = pin!(candidates.try_filter_map(|found| ready(Ok(found)))).try_next().await? else { return Ok((base, Vec::new())) };
        let sysroot = Utf8PathBuf::from(Step::Sysroot.invocation(None, &[]).run(&self.folder, &pinned(toolchain)).await?);
        let sources = sysroot.join("lib/rustlib/src/rust");
        let present = fs_err::tokio::try_exists(&sources).await?;
        self.variables.insert("RUSTUP_TOOLCHAIN".into(), toolchain.into());
        let mapped = format!("{marker}{commit}");
        let missing = Row::new(["source map"]).value(format_args!("{sources} missing")).facts([format_args!("next: rustup component add rust-src --toolchain {toolchain}")]);
        Ok((merged(base, [json!({ "sourceMap": present.then(|| json!({ mapped: sources })) })]), (!present).then_some(missing).into_iter().collect()))
    }
}

impl Target {
    async fn read(pid: u32) -> Result<Self, DerangError> {
        let refresh = ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always).with_environ(UpdateKind::Always).with_exe(UpdateKind::Always).with_cmd(UpdateKind::Always);
        let system = processes(vec![Pid::from_u32(pid)], refresh).await?;
        let process = system.process(Pid::from_u32(pid)).filter(|process| process.status() != ProcessStatus::Dead).ok_or(Fault::Gone { pid })?;
        let pairs = process.environ().iter().filter_map(|entry| entry.to_str()?.split_once('=')).collect_vec();
        let environ = serde_path_to_error::deserialize(MapDeserializer::<_, value::Error>::new(pairs.iter().copied())).map_err(|source| Fault::Environ { pid, source })?;
        let disabled = pairs.iter().find_map(|&(name, value)| match (name.parse::<Diagnostics>(), value) {
            (Ok(variable), "0") => Some(variable),
            (Ok(_) | Err(strum::ParseError::VariantNotFound), _) => None,
        });
        let owned = |path: Option<&Path>| path.and_then(Utf8Path::from_path).map(Utf8Path::to_owned);
        Ok(Self { pid, folder: owned(process.cwd()), executable: owned(process.exe()), arguments: process.cmd().to_vec(), environ, disabled })
    }

    pub(crate) async fn liveness(pid: u32) -> Result<Liveness, DerangError> {
        let system = processes(vec![Pid::from_u32(pid)], ProcessRefreshKind::nothing()).await?;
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

    async fn pipe(&self) -> Result<&Utf8Path, DerangError> {
        let Environ { temporary, suspend, node_options: _ } = &self.environ;
        let (folder, prefix) = (temporary.clone(), format!("clr-debug-pipe-{}-", self.pid));
        let listed = task::spawn_blocking(move || {
            fs_err::read_dir(folder)?.map_ok(|entry| entry.file_name()).process_results(|mut names| names.any(|name| name.as_encoded_bytes().starts_with(prefix.as_bytes())))
        });
        let piped = listed.await.map_err(io::Error::from)??;
        (piped || *suspend == Suspend::Held).then_some(temporary.as_path()).ok_or_else(|| Fault::Pipe { pid: self.pid, folder: temporary.clone(), disabled: self.disabled }.into())
    }

    async fn debugpy(&self, environment: &Environment, children: bool) -> Result<SocketAddr, DerangError> {
        const INJECTED: Duration = Duration::from_secs(10);
        if let Some(address) = self.served(false).await? {
            return Ok(address);
        }
        let refused = |cause| DerangError::from(Fault::Debugpy { pid: self.pid, cause });
        let python = self.executable.as_deref().ok_or_else(|| refused(Unreachable::Unread))?;
        if !defines(python, b"Py_BytesMain").await? {
            return Err(refused(Unreachable::Embedded(python.to_owned())));
        }
        let probe = "import json, sys, sysconfig; print(json.dumps(dict(version=sys.version_info[:2], site=sysconfig.get_path('purelib'))))";
        let probing = Step::Uvx.invocation(None, &["--python", python.as_str(), "--from", "debugpy", "python", "-c", probe]);
        let Probed { version, site } = probing.decoded(&environment.folder, &probing.run(&environment.folder, &environment.variables).await?)?;
        let mut held = tempfile::Builder::new().prefix("derang-").tempdir_in(&self.environ.temporary)?;
        let folder = Utf8PathBuf::try_from(held.path().to_owned())?;
        let script = folder.join("inject.py");
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        let injected = json!({ "site": site, "host": Ipv4Addr::LOCALHOST, "answer": listener.local_addr()?.port(), "folder": folder, "children": children });
        fs_err::tokio::write(&script, [include_str!("inject.py"), &format!("answered(**json.loads({}))\n", Value::String(injected.to_string()))].concat()).await?;
        let remote = Step::Remote.invocation(None, &[python.as_str(), "-c", "import sys; sys.remote_exec(int(sys.argv[1]), sys.argv[2])", &self.pid.to_string(), script.as_str()]);
        let Output { status, stdout: _, stderr } = remote.output(&environment.folder, &environment.variables).await?;
        if !status.success() {
            let arguments = self.arguments.iter().skip(1).cloned().collect();
            return Err(refused(Unreachable::Remote { stderr, executable: python.to_owned(), debugpy: site.join("debugpy"), arguments }));
        }
        held.disable_cleanup(true);
        let answered = async {
            let (mut stream, _) = listener.accept().await?;
            let mut text = String::new();
            stream.read_to_string(&mut text).await.map(|_| text)
        };
        let waited = time::timeout(INJECTED, answered).await;
        let text = waited.map_err(|time::error::Elapsed { .. }| refused(Unreachable::Blocked { pid: self.pid, executable: python.to_owned(), version, limit: INJECTED }))??;
        match remote.decoded(&folder, &text)? {
            Injected::Listening(port) => Ok(SocketAddr::from((Ipv4Addr::LOCALHOST, port))),
            Injected::Listened => self.served(true).await?.ok_or_else(|| refused(Unreachable::Unserved)),
            Injected::Refused(refusal) => Err(Fault::Injected { pid: self.pid, refusal }.into()),
        }
    }

    async fn served(&self, own: bool) -> Result<Option<SocketAddr>, DerangError> {
        let held = tcp_sockets().await?.into_iter().flat_map(|(pids, tcp)| pids.into_iter().map(move |pid| (pid, tcp.clone()))).collect_vec();
        let peers = held.iter().filter(|(pid, tcp)| *pid == self.pid && tcp.state == TcpState::Established && tcp.remote_addr.is_loopback()).map(|(_, tcp)| tcp.remote_port).collect::<BTreeSet<_>>();
        let adapters = held.iter().filter(|(_, tcp)| tcp.state == TcpState::Listen && peers.contains(&tcp.local_port)).map(|(pid, _)| Pid::from_u32(*pid)).collect_vec();
        let system = processes(adapters.clone(), ProcessRefreshKind::nothing().with_exe(UpdateKind::Always)).await?;
        let interpreted = |pid: &&Pid| system.process(**pid).and_then(Process::exe).and_then(Utf8Path::from_path).is_some_and(|exe| Some(exe) == self.executable.as_deref());
        let serving = adapters.iter().filter(interpreted).map(|pid| pid.as_u32()).chain(own.then_some(self.pid)).collect::<BTreeSet<_>>();
        let client = held.iter().find(|(pid, tcp)| serving.contains(pid) && tcp.state == TcpState::Listen && !peers.contains(&tcp.local_port));
        Ok(client.map(|(_, tcp)| SocketAddr::new(tcp.local_addr, tcp.local_port)))
    }

    async fn inspector(&self, environment: &Environment) -> Result<(Url, Option<&'static str>), DerangError> {
        const OPENED: Duration = Duration::from_secs(5);
        let client = Client::builder().no_proxy().redirect(redirect::Policy::none()).timeout(Duration::from_millis(250)).build().map_err(io::Error::other)?;
        let existing = self.listeners().await?;
        if let Some(websocket) = Self::inspection(&client, existing.iter().copied()).await {
            return Ok((websocket, None));
        }
        self.activate_inspector(environment).await?;
        let opened = time::timeout(OPENED, self.opened_inspector(&client, &existing)).await.map_err(|source| Retry::Inspector { pid: self.pid, limit: OPENED, source })??;
        Ok((opened, Some("setImmediate(() => process.getBuiltinModule('node:inspector').close())")))
    }

    async fn opened_inspector(&self, client: &Client, existing: &BTreeSet<SocketAddr>) -> Result<Url, DerangError> {
        let mut probes = time::interval(Duration::from_millis(100));
        loop {
            probes.tick().await;
            let opened = self.listeners().await?;
            if let Some(websocket) = Self::inspection(client, opened.difference(existing).copied()).await {
                return Ok(websocket);
            }
        }
    }

    async fn activate_inspector(&self, environment: &Environment) -> Result<(), DerangError> {
        const PORT: u16 = 9229;
        let disabled = |argument: &OsStr| matches!(argument.to_str(), Some("--disable-sigusr1" | "--disable_sigusr1"));
        let options = self.environ.node_options.split_ascii_whitespace().map(|option| OsStr::new(option.trim_matches('"')));
        let refusal = |cause| DerangError::from(Fault::NodeActivation { pid: self.pid, cause });
        if self.arguments.iter().map(OsString::as_os_str).chain(options).any(disabled) {
            return Err(refusal(NodeActivation::Disabled));
        }
        let executable = self.executable.as_deref().ok_or_else(|| refusal(NodeActivation::Executable))?;
        let start = cfg_select! {
            windows => b"?Start@node@@YAHHQEAPEAD@Z",
            unix => b"_ZN4node5StartEiPPc",
        };
        if !defines(executable, start).await? {
            return Err(refusal(NodeActivation::Executable));
        }
        let holding = tcp_sockets().await?.into_iter().find(|(pids, tcp)| tcp.state == TcpState::Listen && tcp.local_port == PORT && !pids.contains(&self.pid));
        if let Some((holders, _)) = holding {
            return Err(refusal(NodeActivation::Held { port: PORT, holders }));
        }
        cfg_select! {
            windows => {{
                let activation = Invocation::new(environment.find("node").await?, ["-e", format!("process._debugProcess({})", self.pid).as_str()]);
                activation.run(&environment.folder, &environment.variables).await.map(drop)
            }}
            unix => {{
                let _: &Environment = environment;
                signal::kill(unistd::Pid::from_raw(self.pid.cast_signed()), Signal::SIGUSR1).map_err(|source| Fault::Signal { signal: Signal::SIGUSR1, pid: self.pid, source }.into())
            }}
        }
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
        let (owned, foreign): (BTreeSet<_>, BTreeSet<_>) = tcp_sockets()
            .await?
            .into_iter()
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
        let Launch { program: target, args, env, python } = launch;
        let profile = start.language.profile();
        let base = start.cwd.as_deref().unwrap_or(caller);
        let (program, located) = match target {
            Launched::Program(program) => (Some(program.clone()), program.parent().map(Utf8Path::to_owned)),
            Launched::Test(test) => {
                let file = base.join(test.split_once("::").map_or(test.as_str(), |(file, _)| file));
                let folder = file.parent().unwrap_or(base);
                (None, Some(holding(folder, "pyproject.toml").await?.unwrap_or_else(|| folder.to_owned())))
            }
            Launched::Module(_) | Launched::Url(_) => (None, None),
        };
        let mut environment = Environment::of(start.cwd.clone().or(located), caller).await?;
        let temporary = environment.variables.get(OsStr::new("TMPDIR")).map(|folder| folder.display().to_string());
        let debugpy = json!({ "console": "internalConsole", "justMyCode": true, "subProcess": start.children });
        let specific = match (start.language, target) {
            (Language::Javascript, Launched::Url(url)) => json!({ "type": "pwa-chrome", "url": url, "webRoot": environment.folder }),
            (Language::Javascript, Launched::Program(_)) => json!({
                "runtimeExecutable": environment.find("node").await?,
                "console": "internalConsole",
                "outputCapture": "std",
                "sourceMaps": true,
                "autoAttachChildProcesses": start.children,
            }),
            (Language::Python, Launched::Test(test)) => {
                let arguments = iter::chain([base.join(test).into_string(), "-x".to_owned()], args.iter().cloned()).collect_vec();
                merged(json!({ "module": "pytest", "program": null, "args": arguments }), [debugpy])
            }
            (Language::Python, Launched::Module(module)) => merged(json!({ "module": module, "program": null }), [debugpy]),
            (Language::Python, Launched::Program(_)) => debugpy,
            (Language::Dotnet, Launched::Program(executable)) => {
                let opened = executable.clone();
                let read = task::spawn_blocking(move || {
                    FileKind::parse(&ReadCache::new(fs_err::File::open(&opened)?.into_file())).map_err(|source| DerangError::from(Fault::Object { program: opened.clone(), source }))
                });
                let hosted = matches!(read.await.map_err(io::Error::from)??, FileKind::Pe32 | FileKind::Pe64);
                if hosted && environment.executable("dotnet").await?.is_none() {
                    return Err(Fault::Host { program: executable.clone(), folder: environment.folder.clone() }.into());
                }
                json!({ "justMyCode": true, "console": "internalConsole" })
            }
            (Language::Cpp | Language::Rust | Language::Swift | Language::Extendscript, Launched::Program(_)) => json!({}),
            (
                language @ (Language::Javascript | Language::Python | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift | Language::Extendscript),
                unlaunched @ (Launched::Module(_) | Launched::Test(_) | Launched::Url(_)),
            ) => return Err(Retry::Unsupported { language, target: unlaunched.into() }.into()),
        };
        let interpreter = match start.language {
            Language::Python => Some(environment.interpreter(python.as_deref(), program.as_deref()).await?),
            Language::Javascript | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift | Language::Extendscript => None,
        };
        let root = match program.as_deref().and_then(Utf8Path::parent) {
            Some(parent) => holding(parent, ".git").await?,
            None => None,
        };
        #[cfg(target_os = "macos")]
        Signing::debuggable(program.as_deref().filter(|_| profile.has(Feature::Native))).await?;
        if let Some(program) = program.as_deref().filter(|_| profile.has(Feature::Native) && !start.breakpoints.is_empty()) {
            Self::stale(program, sources, root.as_deref()).await?;
        }
        let (reach, configured, rows) = environment.adapter(start.language, None, interpreter.as_deref(), program.as_deref(), root.as_deref()).await?;
        let kept = (start.language == Language::Javascript).then(|| ("TMPDIR", json!(temporary)));
        let quiet = profile.has(Feature::Native).then(|| ("IDE_DISABLED_OS_ACTIVITY_DT_MODE", json!("1")));
        let variables = iter::chain(kept, quiet).map(|(name, value)| (name.to_owned(), value)).chain(env.iter().map(|(name, value)| (name.clone(), json!(value)))).collect::<Map<_, _>>();
        let launched = json!({ "request": "launch", "program": program, "args": args, "cwd": environment.folder, "env": variables, profile.entry: start.stop_on_entry });
        let configuration = merged(launched, [configured, specific, Value::Object(start.settings.clone())]);
        Ok((Self { language: start.language, reach, environment, release: None, rows }, configuration))
    }

    pub(crate) async fn attached(start: &Start<Opened>, target: &Attached, caller: &Utf8Path) -> Result<(Self, Value), DerangError> {
        let target = match target {
            Attached::Pid(pid) => Attached::Pid(Target::read(*pid).await?),
            Attached::Address(address) => Attached::Address(*address),
            Attached::Websocket(websocket) => Attached::Websocket(websocket.clone()),
            Attached::Specifier(specifier) => Attached::Specifier(specifier.clone()),
            Attached::Wait(program) => Attached::Wait(program.clone()),
            Attached::Core { core, program } => Attached::Core { core: core.clone(), program: program.clone() },
        };
        let (folder, binary) = match &target {
            Attached::Pid(process) => (process.folder.clone(), process.executable.clone()),
            Attached::Wait(program) | Attached::Core { core: _, program } => (program.parent().map(Utf8Path::to_owned), Some(program.clone())),
            Attached::Address(_) | Attached::Websocket(_) | Attached::Specifier(_) => (None, None),
        };
        let mut environment = Environment::of(start.cwd.clone().or(folder), caller).await?;
        let (profile, stop) = (start.language.profile(), start.stop_on_entry);
        let inspected = |address: SocketAddr| json!({ "continueOnAttach": !stop, "address": address.ip().to_string(), "port": address.port() });
        let websocket = |address: &str| json!({ "continueOnAttach": !stop, "websocketAddress": address });
        let connected = |address: SocketAddr| json!({ "connect": { "host": address.ip().to_string(), "port": address.port() }, "pathMappings": [{ "localRoot": "/", "remoteRoot": "/" }] });
        let (address, release, specific) = match (start.language, &target) {
            (Language::Javascript, Attached::Pid(process)) => {
                let (opened, release) = process.inspector(&environment).await?;
                (None, release, websocket(opened.as_str()))
            }
            (Language::Javascript, Attached::Address(address)) => (None, None, inspected(*address)),
            (Language::Javascript, Attached::Websocket(address)) => (None, None, websocket(address)),
            (Language::Python, Attached::Pid(process)) => {
                let address = process.debugpy(&environment, start.children).await?;
                (Some(address), None, connected(address))
            }
            (Language::Python, Attached::Address(address)) => (Some(*address), None, connected(*address)),
            (Language::Dotnet, Attached::Pid(process)) => {
                environment.variables.insert("TMPDIR".into(), process.pipe().await?.as_os_str().into());
                (None, None, json!({ profile.process: process.pid, profile.entry: stop }))
            }
            (Language::Cpp | Language::Rust | Language::Swift, Attached::Pid(process)) => {
                #[cfg(target_os = "macos")]
                Signing::debuggable(process.executable.as_deref()).await?;
                (None, None, json!({ profile.process: process.pid, profile.entry: stop }))
            }
            (Language::Cpp | Language::Rust | Language::Swift, Attached::Address(address)) => (Some(*address), None, json!({ profile.entry: stop })),
            (Language::Cpp | Language::Rust | Language::Swift, Attached::Wait(program)) => {
                #[cfg(target_os = "macos")]
                Signing::debuggable(Some(program)).await?;
                (None, None, json!({ "program": program, "waitFor": true, profile.entry: stop }))
            }
            (Language::Cpp | Language::Swift, Attached::Core { core, program }) => (None, None, json!({ "coreFile": core, "program": program })),
            (Language::Rust, Attached::Core { core, program }) => (None, None, json!({ "targetCreateCommands": [format!("target create --core {core:?} {program:?}")], "processCreateCommands": [] })),
            (Language::Extendscript, Attached::Specifier(specifier)) => (None, None, json!({ "specifier": specifier })),
            (
                language @ (Language::Javascript | Language::Python | Language::Dotnet | Language::Cpp | Language::Rust | Language::Swift | Language::Extendscript),
                unattached @ (Attached::Pid(_) | Attached::Address(_) | Attached::Websocket(_) | Attached::Specifier(_) | Attached::Wait(_) | Attached::Core { core: _, program: _ }),
            ) => return Err(Retry::Unsupported { language, target: unattached.into() }.into()),
        };
        let folders = iter::chain(binary.as_deref().and_then(Utf8Path::parent), [environment.folder.as_path()]);
        let root = pin!(stream::iter(folders).then(|base| holding(base, ".git")).try_filter_map(|found| ready(Ok(found)))).try_next().await?;
        let (reach, configured, rows) = environment.adapter(start.language, address, None, binary.as_deref(), root.as_deref()).await?;
        let configuration = merged(json!({ "request": "attach" }), [configured, specific, Value::Object(start.settings.clone())]);
        Ok((Self { language: start.language, reach, environment, release, rows }, configuration))
    }

    async fn stale(program: &Utf8Path, sources: &[Place], root: Option<&Utf8Path>) -> Result<(), DerangError> {
        let files = sources
            .iter()
            .filter_map(|place| match place {
                Place::File(file) => Some(file.clone()),
                Place::Named(_) => None,
            })
            .collect::<BTreeSet<_>>();
        let (program, root) = (program.to_owned(), root.map(Utf8Path::to_owned));
        let compared = task::spawn_blocking(move || {
            let bundled = cfg_select! {
                target_os = "macos" => NSBundle::bundleWithPath(&NSString::from_str(program.as_str())).and_then(|bundle| bundle.executablePath()).map(|path| Utf8PathBuf::from(path.to_string())),
                _ => None::<Utf8PathBuf>,
            };
            let executable = bundled.unwrap_or_else(|| program.clone());
            let symbols = program.with_added_extension("dSYM").join("Contents/Resources/DWARF").join(executable.file_name().unwrap_or_default());
            let module = if fs_err::exists(&symbols)? { symbols } else { executable };
            let base = root.clone().unwrap_or_else(|| Utf8PathBuf::from("/"));
            let Debugged { sources: own, objects } = Self::recorded(&module, None, &base)?;
            let linked = objects
                .iter()
                .map(|(object, member)| Ok::<_, DerangError>(Self::recorded(object, member.as_deref(), &base)?.sources.into_iter().map(|(source, digest)| (source, (digest, object.clone())))));
            let recorded = iter::chain(own.into_iter().map(|(source, digest)| Ok((source, (digest, module.clone())))), linked.flatten_ok()).collect::<Result<BTreeMap<_, _>, _>>()?;
            let checked = recorded.into_iter().filter(|(source, _)| files.contains(source) || (files.is_empty() && root.as_deref().is_some_and(|root| source.starts_with(root))));
            let stale = checked
                .map(|(source, (digest, object))| match fs_err::read(&source) {
                    Ok(bytes) => Ok((Md5::digest(bytes).as_slice() != digest.as_slice()).then_some(Fault::Stale { changed: source, module: object })),
                    Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
                    Err(error) => Err(error),
                })
                .find_map(Result::transpose)
                .transpose()?;
            Ok::<_, DerangError>(stale)
        });
        compared.await.map_err(io::Error::from)??.map_or(Ok(()), |stale| Err(stale.into()))
    }

    fn recorded(module: &Utf8Path, member: Option<&[u8]>, base: &Utf8Path) -> Result<Debugged, DerangError> {
        fn read<'data, R>(binary: &object::File<'data, R>, module: &Utf8Path, base: &Utf8Path) -> Result<Debugged, DerangError>
        where R: ReadRef<'data> {
            let endian = if binary.is_little_endian() { RunTimeEndian::Little } else { RunTimeEndian::Big };
            let unreadable = |source| Fault::Object { program: module.to_owned(), source };
            let malformed = |source| Fault::Dwarf { module: module.to_owned(), source };
            let sections = DwarfSections::load(|id| binary.section_by_name(id.name()).map_or(Ok(Cow::Borrowed(&[][..])), |section| section.uncompressed_data())).map_err(unreadable)?;
            let dwarf = &sections.borrow(|section| EndianSlice::new(section, endian));
            let mut headers = dwarf.units();
            let units = iter::from_fn(|| headers.next().transpose()).map(|header| dwarf.unit(header?)).collect::<gimli::Result<Vec<_>>>().map_err(malformed)?;
            let tables = units.iter().filter_map(|unit| Some((unit, unit.line_program.as_ref()?.header()))).filter(|(_, header)| header.file_has_md5());
            let named = tables.flat_map(|(unit, header)| header.file_names().iter().map(move |file| (unit, header, file))).map(|(unit, header, file)| {
                let directory = file.directory(header).map(|directory| dwarf.attr_string(unit, directory)).transpose()?;
                let parts = [unit.comp_dir, directory, Some(dwarf.attr_string(unit, file.path_name())?)].into_iter().flatten().map(|part| part.to_string_lossy().into_owned());
                Ok::<_, gimli::Error>((iter::once(base.to_string()).chain(parts).collect::<Utf8PathBuf>().components().collect::<Utf8PathBuf>(), *file.md5()))
            });
            let sources = named.collect::<gimli::Result<BTreeMap<_, _>>>().map_err(malformed)?;
            let objects = binary.object_map().objects().iter().map(|object| (Utf8PathBuf::from(String::from_utf8_lossy(object.path()).into_owned()), object.member().map(<[u8]>::to_vec))).collect();
            Ok(Debugged { sources, objects })
        }
        let file = match fs_err::File::open(module) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Debugged::default()),
            Err(error) => return Err(error.into()),
        };
        let size = file.metadata()?.len();
        let cache = ReadCache::new(file.into_file());
        let unreadable = |source| Fault::Object { program: module.to_owned(), source };
        let Some(member) = member else {
            return images(&cache, size, module)?.iter().map(|binary| read(binary, module, base)).fold_ok(Debugged::default(), |mut held, Debugged { sources, objects }| {
                held.sources.extend(sources);
                held.objects.extend(objects);
                held
            });
        };
        let archive = ArchiveFile::parse(&cache).map_err(unreadable)?;
        let found = archive.members().process_results(|mut entries| entries.find(|entry| entry.name() == member)).map_err(unreadable)?;
        let Some(entry) = found else { return Ok(Debugged::default()) };
        read(&object::File::parse(entry.data(&cache).map_err(unreadable)?).map_err(unreadable)?, module, base)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn holding(folder: &Utf8Path, marker: &str) -> Result<Option<Utf8PathBuf>, DerangError> {
    let probes = stream::iter(folder.ancestors()).then(async |ancestor| fs_err::tokio::try_exists(ancestor.join(marker)).await.map(|found| found.then(|| ancestor.to_owned())));
    Ok(pin!(probes.try_filter_map(|found| ready(Ok(found)))).try_next().await?)
}

fn images<'data>(cache: &'data ReadCache<fs::File>, size: u64, program: &Utf8Path) -> Result<Vec<object::File<'data, ReadCacheRange<'data, fs::File>>>, DerangError> {
    let unreadable = |source| Fault::Object { program: program.to_owned(), source };
    let ranges = match FileKind::parse(cache).map_err(unreadable)? {
        FileKind::MachOFat32 => MachOFatFile32::parse(cache).map_err(unreadable)?.arches().iter().map(FatArch::file_range).collect_vec(),
        FileKind::MachOFat64 => MachOFatFile64::parse(cache).map_err(unreadable)?.arches().iter().map(FatArch::file_range).collect_vec(),
        _ => vec![(0, size)],
    };
    Ok(ranges.into_iter().map(|(offset, length)| object::File::parse(cache.range(offset, length))).collect::<object::Result<Vec<_>>>().map_err(unreadable)?)
}

async fn defines(executable: &Utf8Path, symbol: &'static [u8]) -> Result<bool, DerangError> {
    let executable = executable.to_owned();
    let parsed = task::spawn_blocking(move || {
        let file = fs_err::File::open(&executable)?;
        let size = file.metadata()?.len();
        let cache = ReadCache::new(file.into_file());
        let slices = images(&cache, size, &executable)?;
        let found = slices.iter().map(|binary| {
            let name = match binary.format() {
                BinaryFormat::MachO => [b"_".as_slice(), symbol].concat(),
                _ => symbol.to_vec(),
            };
            let exported = binary.exports()?.process_results(|mut symbols| symbols.any(|found| found.name() == NameOrOrdinal::Name(name.as_slice())))?;
            Ok::<_, object::Error>(exported || binary.imports()?.process_results(|mut symbols| symbols.any(|found| found.name() == NameOrOrdinal::Name(name.as_slice())))?)
        });
        Ok::<_, DerangError>(found.process_results(|mut defined| defined.any(identity)).map_err(|source| Fault::Object { program: executable.clone(), source })?)
    });
    parsed.await.map_err(io::Error::from)?
}

async fn processes(pids: Vec<Pid>, refresh: ProcessRefreshKind) -> Result<System, DerangError> {
    let refreshed = task::spawn_blocking(move || {
        let mut system = System::new()?;
        system.refresh_processes_specifics(ProcessesToUpdate::Some(&pids), true, refresh);
        Ok::<_, DerangError>(system)
    });
    refreshed.await.map_err(io::Error::from)?
}

async fn tcp_sockets() -> Result<Vec<(Vec<u32>, TcpSocketInfo)>, DerangError> {
    let listed = task::spawn_blocking(|| {
        let listed = netstat2::iterate_sockets_info(AddressFamilyFlags::IPV4 | AddressFamilyFlags::IPV6, ProtocolFlags::TCP)?;
        let read = listed.filter_map(|socket| socket.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), "socket closed while read")).ok());
        let tcp = read.filter_map(|socket| match socket.protocol_socket_info {
            ProtocolSocketInfo::Tcp(tcp) => Some((socket.associated_pids, tcp)),
            ProtocolSocketInfo::Udp(_) => None,
        });
        Ok::<_, DerangError>(tcp.collect())
    });
    listed.await.map_err(io::Error::from)?
}

fn merged<const N: usize>(document: Value, patches: [Value; N]) -> Value {
    patches.into_iter().fold(document, |mut held, patch| {
        json_patch::merge(&mut held, &patch);
        held
    })
}
