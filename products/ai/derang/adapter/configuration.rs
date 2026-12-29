use core::future::ready;
use core::iter;
use core::net::{Ipv4Addr, SocketAddr};
use core::pin::pin;
#[cfg(target_os = "macos")]
use core::ptr::{self, NonNull};
use std::ffi::OsStr;
#[cfg(target_os = "macos")]
use std::io;
use std::path::Path;

#[cfg(target_os = "macos")]
use camino::FromPathBufError;
use camino::{Utf8Path, Utf8PathBuf};
use dap_types::{StartDebuggingRequestArguments, StartDebuggingRequestArgumentsRequest};
use futures::future::OptionFuture;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use itertools::Itertools as _;
#[cfg(target_os = "macos")]
use objc2_app_kit::NSWorkspace;
#[cfg(target_os = "macos")]
use objc2_core_foundation::{CFBoolean, CFBundle, CFDictionary, CFNumber, CFRetained, CFString, CFType, CFURL};
#[cfg(target_os = "macos")]
use objc2_foundation::NSString;
#[cfg(target_os = "macos")]
use objc2_security::{SecCSFlags, SecCode, SecCodeSignatureFlags, SecStaticCode, kSecCSRequirementInformation, kSecCodeInfoEntitlementsDict, kSecCodeInfoFlags, kSecCodeInfoPlatformIdentifier};
use rasm_mcp::report::Row;
use serde_json::{Value, json};

use super::executable::{RUSTC, inspect_images, rustc_commit};
#[cfg(target_os = "macos")]
use super::target::AttachTarget;
use super::target::{Start, Target};
use super::{Adapter, Debugpy, Environment, Invocation, Language, Prepared, Transport, find_ancestor, merge};
use crate::errors::{DerangError, Fault};
use crate::session::{HANDSHAKE, SourcePath};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const CODE: [&str; 2] = ["com.microsoft.VSCodeInsiders", "com.microsoft.VSCode"];

// --- [TYPES] ---------------------------------------------------------------------------

#[cfg(target_os = "macos")]
#[derive(Debug, Clone, Copy, derive_more::Display)]
pub(crate) enum Signing {
    #[display("runs under the hardened runtime without the get-task-allow entitlement")]
    Hardened,
    #[display("is a platform binary, closed to debuggers under System Integrity Protection")]
    Platform,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) async fn adapter(
    start: &Start<Target>,
    mut environment: Environment,
    places: &[&SourcePath],
    interpreter: Option<&Utf8Path>,
    binary: Option<&Utf8Path>,
    address: Option<SocketAddr>,
    document: Value,
) -> Result<Prepared, DerangError> {
    let profile = start.language.profile();

    #[cfg(target_os = "macos")]
    #[expect(unsafe_code, reason = "Security.framework returns retained signing information as raw pointers and CF dictionaries")]
    OptionFuture::from(binary.filter(|_| profile.native && !matches!(start.target, Target::Attach(AttachTarget::Core { .. }))).map(Utf8Path::to_owned).map(|program| {
        rasm_processes::blocking(move || {
            let url = CFURL::from_file_path(&program)?;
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
            let signing = platform.map(|_| Signing::Platform).or_else(|| (hardened && allowed != Some(true)).then_some(Signing::Hardened))?;
            Some(Fault::Signed { program, signing })
        })
    }))
    .await
    .transpose()
    .map_err(io::Error::other)?
    .flatten()
    .map_or(Ok(()), Err)?;

    let folders = iter::chain(binary.and_then(Utf8Path::parent), [environment.folder.as_path()]);
    let marked = pin!(stream::iter(folders).then(|base| find_ancestor(base, ".git")).try_filter_map(|found| ready(Ok(found)))).try_next().await?;
    let root = marked.unwrap_or_else(|| environment.folder.parent().map_or(&environment.root, |_| &environment.folder).clone());

    let handled = "process handle SIGUSR1 -p true -s false -n false".to_owned();
    let listed = places.iter().filter_map(|place| match place {
        SourcePath::File(file) => Some(format!("source list --file {file:?} --count 1")),
        SourcePath::Virtual(_) => None,
    });
    let (base, missing) = match start.language {
        Language::Javascript => {
            let temporary = environment.variables.get(OsStr::new("TMPDIR")).map(|folder| folder.display().to_string());
            (json!({ "pauseForSourceMap": true, "cwd": environment.folder, "env": { "TMPDIR": temporary } }), None)
        }
        Language::Python => (json!({ "variablePresentation": { "class": "inline", "function": "inline", "protected": "inline", "special": "group" } }), None),
        Language::Dotnet => (json!({ "sourceFileMap": { "/_": root } }), None),
        Language::Cpp | Language::Swift => {
            let commands = iter::chain([handled], listed).map(|command| format!("?{command}")).collect_vec();
            (json!({ "preRunCommands": commands, "sourceMap": [[".", root]], "enableAutoVariableSummaries": true }), None)
        }
        Language::Rust => {
            let commit = OptionFuture::from(binary.map(|binary| inspect_images(binary, |images| images.find(rustc_commit)))).await.transpose()?.flatten();
            let matches_commit = |text: &str| text.lines().filter_map(|line| line.strip_prefix("commit-hash: ")).any(|version| Some(version) == commit.as_deref());
            let (rustup, rustc) = match &commit {
                Some(_) => {
                    let (manager, compiler) = tokio::join!(environment.has_program("rustup"), environment.has_program("rustc"));
                    (manager?, compiler?)
                }
                None => (false, false),
            };
            let current = match OptionFuture::from(rustc.then_some(Invocation::new("rustc", ["-vV"]).run(&environment))).await.transpose() {
                Err(DerangError::Fault(Fault::Exit { .. })) if rustup => None,
                outcome => outcome?,
            };
            let active = current.as_deref().is_some_and(matches_commit);
            let toolchains = OptionFuture::from((rustup && !active).then_some(Invocation::new("rustup", ["toolchain", "list", "--quiet"]).run(&environment))).await.transpose()?;
            let compile = |toolchain: &str, arguments: &[&str]| Invocation::new("rustup", iter::chain(["run", toolchain, "rustc"], arguments.iter().copied()));
            let versions = stream::iter(toolchains.iter().flat_map(|output| output.lines()).filter(|name| !name.contains(char::is_whitespace)))
                .then(async |toolchain| compile(toolchain, &["-vV"]).run(&environment).await.map(|version| matches_commit(&version).then_some(toolchain)));
            let pinned = pin!(versions.try_filter_map(|found| ready(Ok(found)))).try_next().await?;
            let query = active.then(|| Invocation::new("rustc", ["--print", "sysroot"])).or_else(|| pinned.map(|toolchain| compile(toolchain, &["--print", "sysroot"])));
            let located = OptionFuture::from(query.as_ref().map(|invocation| invocation.run(&environment))).await.transpose()?;
            environment.variables.extend(pinned.map(|toolchain| ("RUSTUP_TOOLCHAIN".into(), toolchain.into())));
            let unavailable = |path: &Utf8Path| {
                let hint =
                    pinned.map_or_else(|| "next: ensure rust-src is installed in the active toolchain".to_owned(), |toolchain| format!("next: rustup component add rust-src --toolchain {toolchain}"));
                Row::new(["source map"]).value(format_args!("{path} missing")).facts([hint])
            };
            let (sources, missing) = match located.zip(commit) {
                Some((sysroot, commit)) => {
                    let sources = Utf8PathBuf::from(sysroot).join("lib/rustlib/src/rust");
                    if fs_err::tokio::try_exists(&sources).await? { (Some(json!({ format!("{RUSTC}{commit}"): sources })), None) } else { (None, Some(unavailable(&sources))) }
                }
                None => (None, None),
            };
            let quiet = |command| format!("script _ = lldb.debugger.GetCommandInterpreter().HandleCommand({}, lldb.SBCommandReturnObject())", Value::String(command));
            let commands = iter::chain([handled], listed.map(quiet)).collect_vec();
            (json!({ "preRunCommands": commands, "sourceLanguages": ["rust"], "relativePathBase": root, "sourceMap": sources }), missing)
        }
        Language::Extendscript => (json!({}), None),
    };

    #[cfg(target_os = "macos")]
    let extendscript = || {
        let workspace = NSWorkspace::sharedWorkspace();
        let bundle = |code| {
            let url = workspace.URLForApplicationWithBundleIdentifier(&NSString::from_str(code))?;
            let bundle = CFBundle::new(None, Some(url.as_ref()))?;
            let name = CFString::from_str(&format!("{} Helper (Plugin).app", bundle.executable_url()?.last_path_component()?));
            let frameworks = bundle.private_frameworks_url()?;
            let plugin = CFURL::new_copy_appending_path_component(None, Some(&frameworks), Some(&name), true)?;
            CFBundle::new(None, Some(&plugin))?.executable_url()?.to_file_path()
        };
        CODE.into_iter().find_map(bundle).map(Utf8PathBuf::try_from).transpose().map_err(FromPathBufError::into_io_error)
    };
    let (transport, python) = if let Some(address) = address {
        (Transport::Tcp(address), None)
    } else {
        let direct = |program: Utf8PathBuf| Invocation::new(program, iter::empty::<&str>());
        let (invocation, server, report) = match start.language {
            Language::Javascript => {
                let server = environment.program("js-debug").await?;
                let invocation = Invocation::new(server, ["0", Ipv4Addr::LOCALHOST.to_string().as_str()]);
                let temporary = tempfile::Builder::new()
                    .prefix("derang-")
                    .tempdir_in(["TMPDIR", "TEMP"].iter().find_map(|name| environment.variables.get(OsStr::new(name))).map_or_else(|| Path::new("/tmp"), Path::new))?;
                environment.variables.insert("TMPDIR".into(), temporary.path().into());
                (invocation, Some(("Debug server listening at ", temporary)), None)
            }
            Language::Python => {
                let Debugpy { python, version: (major, minor), .. } = environment.debugpy(interpreter).await?;
                let row = interpreter.map(|found| Row::new(["python"]).value(found).facts([format_args!("{major}.{minor}")]));
                (Invocation::new(python, ["-m", "debugpy.adapter"]), None, row)
            }
            Language::Dotnet => {
                let limit = HANDSHAKE.as_millis().to_string();
                environment.variables.extend(["DNCDBG_STARTUP_TIMEOUT", "DNCDBG_DAP_REQUEST_TIMEOUT"].map(|name| (name.into(), limit.clone().into())));
                (direct(environment.program("dncdbg").await?), None, None)
            }
            Language::Cpp => {
                let selected = environment.program("lldb-dap").await.map(direct);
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
            Language::Rust => (direct(environment.program("codelldb").await?), None, None),
            Language::Extendscript => {
                let helper: Utf8PathBuf = cfg_select! {
                    target_os = "macos" => extendscript()?,
                    _ => None,
                }
                .ok_or(Fault::Helper)?;
                environment.variables.contains_key(OsStr::new("EXTENDSCRIPT_DEBUG")).ok_or_else(|| Fault::Environment { name: "EXTENDSCRIPT_DEBUG", folder: environment.folder.clone() })?;
                environment.variables.insert("ELECTRON_RUN_AS_NODE".into(), "1".into());
                let started = "import('@rasm/extendscript/debug-adapter').then(({ ExtendScriptDebugAdapter }) => ExtendScriptDebugAdapter.start({ extensionFolder: process.env.EXTENDSCRIPT_DEBUG }))";
                (Invocation::new(helper, ["-e", started]), None, None)
            }
        };
        (Transport::Process { invocation, server }, report)
    };

    let request = match start.target {
        Target::Launch(_) => StartDebuggingRequestArgumentsRequest::Launch,
        Target::Attach(_) => StartDebuggingRequestArgumentsRequest::Attach,
    };
    let configuration = merge(base, &[json!({ "request": request, "type": profile.kind, profile.entry: start.stop_on_entry }), document, Value::Object(start.settings.clone())]);
    let adapter = Adapter { environment, root, release: None };
    Ok(Prepared { adapter, transport, arguments: StartDebuggingRequestArguments { configuration, request }, notice: missing.or(python) })
}
