use core::convert::identity;
use core::future::ready;
use core::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use core::pin::pin;
#[cfg(target_os = "macos")]
use core::ptr::{self, NonNull};
use core::time::Duration;
use core::{fmt, iter};
use std::collections::{BTreeMap, BTreeSet};
use std::error::Report;
use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};
use std::process::{Output, Stdio};
use std::{env, io};

use camino::{FromPathBufError, Utf8Path, Utf8PathBuf};
use dap_types::ExceptionBreakpointsFilter;
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::{Either, Itertools as _};
use memchr::memmem;
use netstat2::{AddressFamilyFlags, ProtocolFlags, ProtocolSocketInfo, TcpSocketInfo, TcpState};
#[cfg(target_os = "macos")]
use objc2_app_kit::NSWorkspace;
#[cfg(target_os = "macos")]
use objc2_core_foundation::{CFBoolean, CFDictionary, CFNumber, CFRetained, CFString, CFType, CFURL};
#[cfg(target_os = "macos")]
use objc2_foundation::{NSBundle, ns_string};
#[cfg(target_os = "macos")]
use objc2_security::{SecCSFlags, SecCode, SecCodeSignatureFlags, SecStaticCode, kSecCSRequirementInformation, kSecCodeInfoEntitlementsDict, kSecCodeInfoFlags, kSecCodeInfoPlatformIdentifier};
use object::read::macho::{FatArch, MachOFatFile32, MachOFatFile64};
use object::{BinaryFormat, FileKind, NameOrOrdinal, Object as _, ReadCache};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_mcp::Row;
use reqwest::{Client, Url, redirect};
use schemars::JsonSchema;
use serde::de::DeserializeOwned;
use serde::de::value::{self, MapDeserializer};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sysinfo::{Pid, Process, ProcessRefreshKind, ProcessStatus, ProcessesToUpdate, System, UpdateKind};
use tempfile::TempDir;
use tokio::io::AsyncReadExt as _;
use tokio::net::TcpListener;
use tokio::process::Command;
use tokio::{task, time};
use tokio_util::task::TaskTracker;

use crate::session::Place;
use crate::tools::{Attached, Launch, Launched, Opened, Start};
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
        let allowed = entries.get(unsafe { kSecCodeInfoEntitlementsDict }).and_then(|held| {
            let entitlements = unsafe { held.downcast_ref::<CFDictionary>()?.cast_unchecked::<CFString, CFType>() };
            entitlements.get(&CFString::from_static_str("com.apple.security.get-task-allow"))?.downcast_ref::<CFBoolean>().map(CFBoolean::as_bool)
        });
        platform.map(|_| Self::Platform).or_else(|| (hardened && allowed != Some(true)).then_some(Self::Hardened))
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
    pub(crate) root: Utf8PathBuf,
    pub(crate) release: Option<&'static str>,
    pub(crate) rows: Vec<Row>,
}

#[derive(Debug)]
pub(crate) struct Target {
    pub(crate) pid: u32,
    folder: Option<Utf8PathBuf>,
    executable: Option<Utf8PathBuf>,
    arguments: Vec<OsString>,
    environ: Environ,
    disabled: Option<Diagnostics>,
}

#[derive(Debug, Deserialize)]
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
            Self::Dotnet => Profile { kind: "coreclr", entry: "stopAtEntry", .. },
            Self::Cpp | Self::Swift => Profile { kind: "lldb-dap", console: "`", features: &[Feature::Native], .. },
            Self::Rust => Profile { kind: "lldb", features: &[Feature::Native], .. },
            Self::Extendscript => Profile { kind: "extendscript", .. },
        }
    }

    pub(crate) fn arms(self, opened: &Opened, filter: &ExceptionBreakpointsFilter) -> bool {
        let default = filter.default.unwrap_or_default();
        let named = |implied: &str| default || filter.filter == implied;
        match self {
            Self::Python if matches!(opened, Opened::Attach(_)) => false,
            Self::Python if matches!(opened, Opened::Launch(Launch { program: Launched::Test(_), .. })) => named("userUnhandled"),
            Self::Rust => named("rust_panic"),
            Self::Javascript | Self::Python | Self::Dotnet | Self::Cpp | Self::Swift | Self::Extendscript => default,
        }
    }
}

impl Profile {
    pub(crate) fn has(&self, feature: Feature) -> bool { self.features.contains(&feature) }
}

impl Invocation {
    fn new(program: &str, arguments: impl IntoIterator<Item: Into<String>>) -> Self { Self { program: program.into(), arguments: arguments.into_iter().map(Into::into).collect() } }

    async fn output(&self, Environment { folder, variables, .. }: &Environment) -> Result<Output, DerangError> {
        let mut command = Command::new(&self.program);
        command.args(&self.arguments).current_dir(folder).env_clear().envs(variables).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        let ended = try bikeshed io::Result<_> {
            let mut child = rasm_process::grouped(command, GRACE)?;
            let (mut printed, mut reported) = child.stdout().take().zip(child.stderr().take()).ok_or(io::ErrorKind::BrokenPipe)?;
            let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
            let (status, out, err) = tokio::join!(child.wait(), printed.read_to_end(&mut stdout), reported.read_to_end(&mut stderr));
            out.and(err)?;
            Output { status: status?, stdout, stderr }
        };
        ended.map_err(|source| Fault::Tool { invocation: Box::new(self.clone()), folder: folder.clone(), source }.into())
    }

    async fn run(&self, environment: &Environment) -> Result<String, DerangError> {
        let Output { status, stdout, stderr } = self.output(environment).await?;
        let text = |bytes: Vec<u8>| String::from_utf8_lossy_owned(bytes).trim().to_owned();
        status.success().then(|| text(stdout)).ok_or_else(|| Fault::Exit { invocation: Box::new(self.clone()), folder: environment.folder.clone(), status, stderr: text(stderr) }.into())
    }

    fn decoded<T>(&self, folder: &Utf8Path, text: &str) -> Result<T, DerangError>
    where T: DeserializeOwned {
        serde_path_to_error::deserialize(&mut serde_json::Deserializer::from_str(text))
            .map_err(|source| Fault::Decoded { invocation: Box::new(self.clone()), folder: folder.to_owned(), source }.into())
    }
}

impl Environment {
    pub(crate) async fn of(folder: Option<Utf8PathBuf>, caller: &Utf8Path) -> Result<Self, DerangError> {
        let root = holding(caller, ".git").await?.unwrap_or_else(|| caller.to_owned());
        let server = env::vars_os().filter(|(name, _)| !["VIRTUAL_ENV", "CONDA_PREFIX"].map(OsStr::new).contains(&name.as_os_str())).collect::<BTreeMap<_, _>>();
        let project = async |within: &Utf8Path| {
            let mut held = Self { folder: within.to_owned(), variables: server.clone(), root: root.clone() };
            if held.finds("mise").await? {
                let mise = Invocation::new("mise", ["env", "--json"]);
                let stated = mise.decoded::<BTreeMap<String, String>>(within, &mise.run(&held).await?)?;
                held.variables.extend(stated.into_iter().map(|(name, value)| (name.into(), value.into())));
            }
            Ok::<_, DerangError>(held)
        };
        let folder = folder.unwrap_or_else(|| caller.to_owned());
        let (own, theirs) = tokio::join!(project(&folder), project(caller));
        let (mut own, theirs) = (own?, theirs?);
        let path = env::join_paths([&own, &theirs].into_iter().filter_map(|held| held.variables.get(OsStr::new("PATH"))).flat_map(env::split_paths)).map_err(io::Error::other)?;
        own.variables.insert("PATH".into(), path);
        Ok(own)
    }

    async fn finds(&self, name: &'static str) -> Result<bool, DerangError> {
        let (search, folder) = (self.variables.get(OsStr::new("PATH")).cloned(), self.folder.clone());
        match task::spawn_blocking(move || which::which_in(name, search, folder)).await.map_err(io::Error::from)? {
            Ok(_) => Ok(true),
            Err(which::Error::CannotFindBinaryPath) => Ok(false),
            Err(source) => Err(Fault::Missing { name, folder: self.folder.clone(), source }.into()),
        }
    }

    async fn installed(&self, spec: &str) -> Result<Utf8PathBuf, DerangError> {
        Invocation::new("mise", ["install", spec]).run(self).await?;
        Ok(Invocation::new("mise", ["bin-paths", spec]).run(self).await?.into())
    }

    async fn interpreter(&self, python: Option<&Utf8Path>, script: Option<&Utf8Path>) -> Result<Utf8PathBuf, DerangError> {
        let declared = match (python, script) {
            (Some(python), _) => return Ok(python.to_owned()),
            (None, Some(script)) => fs_err::tokio::read_to_string(script).await?.lines().any(|line| line.trim_end() == "# /// script").then_some(script),
            (None, None) => None,
        };
        let project = self.variables.get(OsStr::new("UV_PROJECT_ENVIRONMENT")).map(|environment| environment.display().to_string());
        let request = match declared {
            Some(inline) => {
                let locked = fs_err::tokio::try_exists(inline.with_added_extension("lock")).await?.then_some("--locked");
                Invocation::new("uv", iter::chain(["sync", "--script", inline.as_str()], locked)).run(self).await?;
                vec!["--script", inline.as_str()]
            }
            None => project.iter().map(String::as_str).collect(),
        };
        Ok(Invocation::new("uv", iter::chain(["python", "find"], request)).run(self).await?.into())
    }

    async fn adapter(mut self, start: &Start<Opened>, places: &[Place], interpreter: Option<&Utf8Path>, binary: Option<&Utf8Path>, document: Value) -> Result<(Adapter, Value), DerangError> {
        let profile = start.language.profile();
        #[cfg(target_os = "macos")]
        if let Some(program) = binary.filter(|_| profile.has(Feature::Native) && !matches!(start.target, Opened::Attach(Attached::Core { .. }))).map(Utf8Path::to_owned) {
            let signed = task::spawn_blocking(move || Signing::of(&program).map(|signing| Fault::Signed { program, signing })).await.map_err(io::Error::from)?;
            signed.map_or(Ok(()), Err)?;
        }
        let folders = iter::chain(binary.and_then(Utf8Path::parent), [self.folder.as_path()]);
        let marked = pin!(stream::iter(folders).then(|base| holding(base, ".git")).try_filter_map(|found| ready(Ok(found)))).try_next().await?;
        let root = marked.unwrap_or_else(|| self.folder.parent().map_or(&self.root, |_| &self.folder).clone());
        let handled = "process handle SIGUSR1 -p true -s false -n false".to_owned();
        let listed = places.iter().filter_map(|place| match place {
            Place::File(file) => Some(format!("source list --file {file:?} --count 1")),
            Place::Named(_) => None,
        });
        let (reach, base, missing) = match start.language {
            Language::Javascript => {
                let spec = "github:microsoft/vscode-js-debug[asset_pattern=js-debug-dap-*.tar.gz,bin_path=js-debug/src]@latest";
                let server = self.installed(spec).await?.join("dapDebugServer.js");
                let invocation = Invocation::new("node", ["--disable-warning=DEP0169", server.as_str(), "0", Ipv4Addr::LOCALHOST.to_string().as_str()]);
                let original = self.variables.get(OsStr::new("TMPDIR")).cloned();
                let temporary = tempfile::Builder::new().prefix("derang-").tempdir_in(original.clone().map_or_else(|| Environ::default().temporary.into(), PathBuf::from))?;
                self.variables.insert("TMPDIR".into(), temporary.path().into());
                let reach = Reach::Announced { invocation, announcement: "Debug server listening at ", temporary };
                (reach, json!({ "pauseForSourceMap": true, "cwd": self.folder, "env": { "TMPDIR": original.map(|folder| folder.display().to_string()) } }), None)
            }
            Language::Python => {
                let pinned = interpreter.into_iter().flat_map(|python| ["--python", python.as_str()]);
                let presented = json!({ "class": "inline", "function": "inline", "protected": "inline", "special": "group" });
                (Reach::Pipes(Invocation::new("uvx", iter::chain(pinned, ["--from", "debugpy", "debugpy-adapter"]))), json!({ "variablePresentation": presented }), None)
            }
            Language::Dotnet => {
                let spec = r"github:viewizard/dncdbg[matching_regex=^dncdbg-[\d.]+-(linux|macos|windows)-(arm64|x64)\.(tar\.gz|zip)$]@latest";
                (Reach::Pipes(Invocation::new(self.installed(spec).await?.join("dncdbg").as_str(), iter::empty::<&str>())), json!({ "sourceFileMap": { "/_": root } }), None)
            }
            Language::Cpp | Language::Swift => {
                let own = start.language == Language::Cpp && self.finds("lldb-dap").await?;
                let invocation = if own { Invocation::new("lldb-dap", iter::empty::<&str>()) } else { Invocation::new("xcrun", ["lldb-dap"]) };
                let commands = iter::chain([handled], listed).map(|command| format!("?{command}")).collect_vec();
                (Reach::Pipes(invocation), json!({ "preRunCommands": commands, "sourceMap": [[".", root]], "enableAutoVariableSummaries": true }), None)
            }
            Language::Rust => {
                let spec = "github:vadimcn/codelldb[bin_path=extension/adapter,format=zip]@latest";
                let (sources, missing) = self.toolchain(binary).await?;
                let quiet = |command| format!("script _ = lldb.debugger.GetCommandInterpreter().HandleCommand({}, lldb.SBCommandReturnObject())", Value::String(command));
                let commands = iter::chain([handled], listed.map(quiet)).collect_vec();
                let base = json!({ "preRunCommands": commands, "sourceLanguages": ["rust"], "relativePathBase": root, "sourceMap": sources });
                (Reach::Pipes(Invocation::new(self.installed(spec).await?.join("codelldb").as_str(), iter::empty::<&str>())), base, missing)
            }
            Language::Extendscript => {
                let helper = cfg_select! {
                    target_os = "macos" => {{
                        let code = NSWorkspace::sharedWorkspace().URLForApplicationWithBundleIdentifier(ns_string!(CODE)).and_then(|url| NSBundle::bundleWithURL(&url));
                        let plugin = code.and_then(|bundle| bundle.privateFrameworksURL()?.URLByAppendingPathComponent(ns_string!("Code Helper (Plugin).app")));
                        plugin.and_then(|url| NSBundle::bundleWithURL(&url)?.executablePath()).map(|path| path.to_string())
                    }}
                    _ => None::<String>,
                };
                let resolve = "require.resolve('@rasm/extendscript/debug-adapter', { paths: process.argv.slice(1) })";
                let script = Invocation::new("node", ["--print", resolve, self.folder.as_str(), self.root.as_str()]).run(&self).await?;
                self.variables.insert("ELECTRON_RUN_AS_NODE".into(), "1".into());
                (Reach::Pipes(Invocation::new(&helper.ok_or(Fault::Helper)?, [script])), json!({}), None)
            }
        };
        let configuration = merged(base, [json!({ "type": profile.kind, profile.entry: start.stop_on_entry }), document, Value::Object(start.settings.clone())]);
        Ok((Adapter { language: start.language, reach, environment: self, root, release: None, rows: missing.into_iter().collect() }, configuration))
    }

    async fn toolchain(&mut self, binary: Option<&Utf8Path>) -> Result<(Option<Value>, Option<Row>), DerangError> {
        const MARKER: &str = "/rustc/";
        let Some(binary) = binary.map(Utf8Path::to_owned) else { return Ok((None, None)) };
        let scanned = task::spawn_blocking(move || {
            let bytes = fs_err::read(binary)?;
            let hash = memmem::find_iter(&bytes, MARKER).find_map(|at| bytes.get(at + MARKER.len()..)?.get(..40).filter(|hash| hash.iter().all(u8::is_ascii_hexdigit)));
            Ok::<_, io::Error>(hash.map(|hash| String::from_utf8_lossy(hash).into_owned()))
        });
        let (Some(commit), true) = (scanned.await.map_err(io::Error::from)??, self.finds("rustup").await?) else { return Ok((None, None)) };
        let listed = Invocation::new("rustup", ["toolchain", "list", "--quiet"]).run(self).await?;
        let candidates = stream::iter(listed.lines()).then(async |toolchain| {
            let described = Invocation::new("rustup", ["run", toolchain, "rustc", "-vV"]).run(self).await?;
            Ok::<_, DerangError>(described.lines().any(|line| line.strip_prefix("commit-hash: ") == Some(commit.as_str())).then_some(toolchain))
        });
        let Some(toolchain) = pin!(candidates.try_filter_map(|found| ready(Ok(found)))).try_next().await? else { return Ok((None, None)) };
        let sources = Utf8PathBuf::from(Invocation::new("rustup", ["run", toolchain, "rustc", "--print", "sysroot"]).run(self).await?).join("lib/rustlib/src/rust");
        self.variables.insert("RUSTUP_TOOLCHAIN".into(), toolchain.into());
        let present = fs_err::tokio::try_exists(&sources).await?;
        let missing = Row::new(["source map"]).value(format_args!("{sources} missing")).facts([format_args!("next: rustup component add rust-src --toolchain {toolchain}")]);
        Ok((present.then(|| json!({ format!("{MARKER}{commit}"): sources })), (!present).then_some(missing)))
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
        let Environ { temporary, suspend, .. } = &self.environ;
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
        let probing = Invocation::new("uvx", ["--python", python.as_str(), "--from", "debugpy", "python", "-c", probe]);
        let Probed { version, site } = probing.decoded(&environment.folder, &probing.run(environment).await?)?;
        let mut held = tempfile::Builder::new().prefix("derang-").tempdir_in(&self.environ.temporary)?;
        let folder = Utf8PathBuf::try_from(held.path().to_owned()).map_err(FromPathBufError::into_io_error)?;
        let script = folder.join("inject.py");
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        let injected = json!({ "site": site, "host": Ipv4Addr::LOCALHOST, "answer": listener.local_addr()?.port(), "folder": folder, "children": children });
        fs_err::tokio::write(&script, [include_str!("inject.py"), &format!("answered(**json.loads({}))\n", Value::String(injected.to_string()))].concat()).await?;
        let remote = Invocation::new("sudo", ["-n", python.as_str(), "-c", "import sys; sys.remote_exec(int(sys.argv[1]), sys.argv[2])", self.pid.to_string().as_str(), script.as_str()]);
        let Output { status, stderr, .. } = remote.output(environment).await?;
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
        const PORT: u16 = 9229;
        let client = Client::builder().no_proxy().redirect(redirect::Policy::none()).timeout(Duration::from_millis(250)).build().map_err(io::Error::other)?;
        let existing = self.listeners().await?;
        if let Some(websocket) = Self::inspection(&client, existing.iter().copied()).await {
            return Ok((websocket, None));
        }
        let refused = |cause| DerangError::from(Fault::NodeActivation { pid: self.pid, cause });
        let disabled = |argument: &OsStr| matches!(argument.to_str(), Some("--disable-sigusr1" | "--disable_sigusr1"));
        let options = self.environ.node_options.split_ascii_whitespace().map(|option| OsStr::new(option.trim_matches('"')));
        if self.arguments.iter().map(OsString::as_os_str).chain(options).any(disabled) {
            return Err(refused(NodeActivation::Disabled));
        }
        let executable = self.executable.as_deref().ok_or_else(|| refused(NodeActivation::Executable))?;
        let start = cfg_select! {
            windows => b"?Start@node@@YAHHQEAPEAD@Z",
            unix => b"_ZN4node5StartEiPPc",
        };
        if !defines(executable, start).await? {
            return Err(refused(NodeActivation::Executable));
        }
        let holding = tcp_sockets().await?.into_iter().find(|(pids, tcp)| tcp.state == TcpState::Listen && tcp.local_port == PORT && !pids.contains(&self.pid));
        if let Some((holders, _)) = holding {
            return Err(refused(NodeActivation::Held { port: PORT, holders }));
        }
        Invocation::new("node", ["-e", format!("process._debugProcess({})", self.pid).as_str()]).run(environment).await?;
        let deadline = time::Instant::now() + OPENED;
        let mut probes = time::interval(Duration::from_millis(100));
        loop {
            let probe = async {
                probes.tick().await;
                let added = &self.listeners().await? - &existing;
                Ok::<_, DerangError>(Self::inspection(&client, added.into_iter()).await)
            };
            let opened = time::timeout_at(deadline, probe).await.map_err(|source| Fault::Inspector { pid: self.pid, limit: OPENED, source })?;
            if let Some(websocket) = opened? {
                return Ok((websocket, Some("setImmediate(() => process.getBuiltinModule('node:inspector').close())")));
            }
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
    pub(crate) async fn launched(start: &Start<Opened>, launch: &Launch, caller: &Utf8Path, places: &[Place]) -> Result<(Self, Value), DerangError> {
        let Launch { program: target, args, env, python } = launch;
        let base = start.cwd.as_deref().unwrap_or(caller);
        let (program, module, arguments, folder) = match target {
            Launched::Program(program) => (Some(program.as_path()), None, args.clone(), program.parent().map(Utf8Path::to_owned)),
            Launched::Module(module) => (None, Some(module.as_str()), args.clone(), None),
            Launched::Test(test) => {
                let file = base.join(test.split_once("::").map_or(test.as_str(), |(file, _)| file));
                let folder = file.parent().unwrap_or(base);
                let arguments = iter::chain([base.join(test).into_string(), "-x".to_owned()], args.iter().cloned()).collect();
                (None, Some("pytest"), arguments, Some(holding(folder, "pyproject.toml").await?.unwrap_or_else(|| folder.to_owned())))
            }
            Launched::Url(_) => (None, None, args.clone(), None),
        };
        let environment = Environment::of(start.cwd.clone().or(folder), caller).await?;
        let specific = match target {
            Launched::Url(url) if start.language == Language::Javascript => json!({ "type": "pwa-chrome", "url": url, "webRoot": environment.folder }),
            Launched::Program(_) if start.language == Language::Javascript => json!({ "outputCapture": "std", "autoAttachChildProcesses": start.children }),
            Launched::Program(_) | Launched::Module(_) | Launched::Test(_) if start.language == Language::Python => json!({ "console": "internalConsole", "subProcess": start.children }),
            Launched::Program(assembly) if start.language == Language::Dotnet => {
                fs_err::tokio::metadata(assembly).await?;
                if assembly.extension() == Some("dll") && !environment.finds("dotnet").await? {
                    return Err(Fault::Host { program: assembly.clone(), folder: environment.folder }.into());
                }
                json!({ "console": "internalConsole" })
            }
            Launched::Program(_) if start.language.profile().has(Feature::Native) => json!({ "env": { "IDE_DISABLED_OS_ACTIVITY_DT_MODE": "1" } }),
            Launched::Program(_) => json!({}),
            unlaunched @ (Launched::Module(_) | Launched::Test(_) | Launched::Url(_)) => return Err(Fault::Unsupported { language: start.language, target: unlaunched.into() }.into()),
        };
        let interpreter = OptionFuture::from((start.language == Language::Python).then(|| environment.interpreter(python.as_deref(), program))).await.transpose()?;
        let interpreters = interpreter.as_ref().map(|found| [found]);
        let launched = json!({ "request": "launch", "program": program, "module": module, "args": arguments, "cwd": environment.folder, "env": env, "python": interpreters });
        environment.adapter(start, places, interpreter.as_deref(), program, merged(specific, [launched])).await
    }

    pub(crate) async fn attached(start: &Start<Opened>, target: &Attached, caller: &Utf8Path, tracker: &TaskTracker) -> Result<(Self, Value), DerangError> {
        let (folder, binary, process) = match target {
            Attached::Pid(pid) => {
                let process = Target::read(*pid).await?;
                (process.folder.clone(), process.executable.clone(), Some(process))
            }
            Attached::Wait(program) | Attached::Core { program, .. } => (program.parent().map(Utf8Path::to_owned), Some(program.clone()), None),
            Attached::Uxp(built) => (Some(uxp::scripted(built).map_or(built.as_path(), |(_, folder, _)| folder).to_owned()), None, None),
            Attached::Address(_) | Attached::Websocket(_) | Attached::Specifier(_) => (None, None, None),
        };
        let mut environment = Environment::of(start.cwd.clone().or(folder), caller).await?;
        let (language, native, running) = (start.language, start.language.profile().has(Feature::Native), !start.stop_on_entry);
        let connected = |address: SocketAddr| json!({ "connect": { "host": address.ip(), "port": address.port() }, "pathMappings": [{ "localRoot": "/", "remoteRoot": "/" }] });
        let (address, release, specific) = match (target, &process) {
            (Attached::Pid(_), Some(process)) if language == Language::Javascript => {
                let (opened, release) = process.inspector(&environment).await?;
                (None, release, json!({ "continueOnAttach": running, "websocketAddress": opened.as_str() }))
            }
            (Attached::Websocket(opened), _) if language == Language::Javascript => (None, None, json!({ "continueOnAttach": running, "websocketAddress": opened })),
            (Attached::Uxp(target), _) if language == Language::Javascript => {
                let opened = uxp::attached(target, tracker).await.map_err(Fault::from)?;
                (None, None, json!({ "continueOnAttach": running, "websocketAddress": format!("ws://{opened}") }))
            }
            (Attached::Address(opened), _) if language == Language::Javascript => (None, None, json!({ "continueOnAttach": running, "address": opened.ip(), "port": opened.port() })),
            (Attached::Pid(_), Some(process)) if language == Language::Python => {
                let address = process.debugpy(&environment, start.children).await?;
                (Some(address), None, connected(address))
            }
            (Attached::Address(address), _) if language == Language::Python => (Some(*address), None, connected(*address)),
            (Attached::Address(address), _) if native => (Some(*address), None, json!({})),
            (Attached::Pid(pid), Some(process)) if language == Language::Dotnet => {
                environment.variables.insert("TMPDIR".into(), process.pipe().await?.as_os_str().into());
                (None, None, json!({ "processId": pid }))
            }
            (Attached::Pid(pid), _) if native => (None, None, json!({ "pid": pid })),
            (Attached::Wait(program), _) if native => (None, None, json!({ "program": program, "waitFor": true })),
            (Attached::Core { core, program }, _) if language == Language::Rust =>
                (None, None, json!({ "targetCreateCommands": [format!("target create --core {core:?} {program:?}")], "processCreateCommands": [] })),
            (Attached::Core { core, program }, _) if native => (None, None, json!({ "coreFile": core, "program": program })),
            (Attached::Specifier(specifier), _) if language == Language::Extendscript => (None, None, json!({ "specifier": specifier })),
            (unattached @ (Attached::Pid(_) | Attached::Address(_) | Attached::Websocket(_) | Attached::Uxp(_) | Attached::Specifier(_) | Attached::Wait(_) | Attached::Core { .. }), _) =>
                return Err(Fault::Unsupported { language, target: unattached.into() }.into()),
        };
        let (adapter, configuration) = environment.adapter(start, &[], None, binary.as_deref(), merged(specific, [json!({ "request": "attach" })])).await?;
        Ok((Self { reach: address.map_or(adapter.reach, Reach::Address), release, ..adapter }, configuration))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn holding(folder: &Utf8Path, marker: &str) -> Result<Option<Utf8PathBuf>, DerangError> {
    let probes = stream::iter(folder.ancestors()).then(async |ancestor| fs_err::tokio::try_exists(ancestor.join(marker)).await.map(|found| found.then(|| ancestor.to_owned())));
    Ok(pin!(probes.try_filter_map(|found| ready(Ok(found)))).try_next().await?)
}

async fn defines(executable: &Utf8Path, symbol: &'static [u8]) -> Result<bool, DerangError> {
    let executable = executable.to_owned();
    let parsed = task::spawn_blocking(move || {
        let file = fs_err::File::open(&executable)?;
        let size = file.metadata()?.len();
        let cache = ReadCache::new(file.into_file());
        let defined = || {
            let ranges = match FileKind::parse(&cache)? {
                FileKind::MachOFat32 => MachOFatFile32::parse(&cache)?.arches().iter().map(FatArch::file_range).collect_vec(),
                FileKind::MachOFat64 => MachOFatFile64::parse(&cache)?.arches().iter().map(FatArch::file_range).collect_vec(),
                _ => vec![(0, size)],
            };
            let found = ranges.into_iter().map(|(offset, length)| {
                let binary = object::File::parse(cache.range(offset, length))?;
                let name = match binary.format() {
                    BinaryFormat::MachO => [b"_".as_slice(), symbol].concat(),
                    _ => symbol.to_vec(),
                };
                let exported = binary.exports()?.map_ok(|export| export.name() == NameOrOrdinal::Name(name.as_slice()));
                let imported = binary.imports()?.map_ok(|import| import.name() == NameOrOrdinal::Name(name.as_slice()));
                iter::chain(exported, imported).process_results(|mut named| named.any(identity))
            });
            found.process_results(|mut slices| slices.any(identity))
        };
        Ok::<_, DerangError>(defined().map_err(|source| Fault::Object { program: executable.clone(), source })?)
    });
    parsed.await.map_err(io::Error::from)?
}

async fn processes(pids: Vec<Pid>, refresh: ProcessRefreshKind) -> Result<System, DerangError> {
    let refreshed = task::spawn_blocking(move || {
        let mut system = System::new().map_err(io::Error::other)?;
        system.refresh_processes_specifics(ProcessesToUpdate::Some(&pids), true, refresh);
        Ok::<_, io::Error>(system)
    });
    Ok(refreshed.await.map_err(io::Error::from)??)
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
    Ok(listed.await.map_err(io::Error::from)??)
}

fn merged<const N: usize>(document: Value, patches: [Value; N]) -> Value {
    patches.into_iter().fold(document, |mut held, patch| {
        json_patch::merge(&mut held, &patch);
        held
    })
}
