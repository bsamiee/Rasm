use core::convert::identity;
use std::error::Report;
use std::{env, fs, panic};

use camino::Utf8Path;
use itertools::{Either, Itertools as _};
use memchr::memmem;
#[cfg(target_os = "macos")]
use objc2_core_foundation::{CFBundle, CFURL};
use object::read::ReadCacheRange;
use object::read::macho::{FatArch, MachOFatFile32, MachOFatFile64};
use object::{BinaryFormat, FileKind, NameOrOrdinal, Object as _, ObjectSection as _, ReadCache, SectionKind};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use tokio::task;

use super::Language;
use super::attach::TargetProcess;
use crate::errors::{DerangError, Fault};
use crate::tools::{AttachTarget, Launch, LaunchTarget, Target};

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(super) const RUSTC: &str = "/rustc/";
pub(super) const PYTHON_MAIN: &[u8] = b"Py_BytesMain";
pub(super) const NODE_START: &[u8] = cfg_select! {
    windows => b"?Start@node@@YAHHQEAPEAD@Z",
    unix => b"_ZN4node5StartEiPPc",
};

impl Target {
    pub(crate) async fn language(&self) -> Result<Option<Language>, DerangError> {
        fn compiled<'data>(image: &object::File<'data, ReadCacheRange<'data, fs::File>>) -> object::Result<Option<Language>> {
            let swift = image.sections().map(|section| Ok::<_, object::Error>(section.name()?.contains("swift5_"))).process_results(|mut swift| swift.any(identity))?;
            Ok(Some(if swift { Language::Swift } else { rustc_commit(image)?.map_or(Language::Cpp, |_| Language::Rust) }))
        }
        fn interpreted<'data>(image: &object::File<'data, ReadCacheRange<'data, fs::File>>) -> object::Result<Option<Language>> {
            Ok(match imports_or_exports(image, NODE_START)? {
                Some(()) => Some(Language::Javascript),
                None => imports_or_exports(image, PYTHON_MAIN)?.map(|()| Language::Python),
            })
        }
        match self {
            Self::Launch(Launch { program: LaunchTarget::Module(_) | LaunchTarget::Test(_), .. }) => Ok(Some(Language::Python)),
            Self::Launch(Launch { program: LaunchTarget::Url(_), .. }) | Self::Attach(AttachTarget::Websocket(_) | AttachTarget::Uxp(_)) => Ok(Some(Language::Javascript)),
            Self::Attach(AttachTarget::Specifier(_)) => Ok(Some(Language::Extendscript)),
            Self::Attach(AttachTarget::Address(_)) => Ok(None),
            Self::Launch(Launch { program: LaunchTarget::Program(program), .. }) | Self::Attach(AttachTarget::Wait(program) | AttachTarget::Core { program, .. }) => match program.extension() {
                Some("py" | "pyw") => Ok(Some(Language::Python)),
                Some("js" | "cjs" | "mjs" | "ts" | "cts" | "mts") => Ok(Some(Language::Javascript)),
                Some("jsx" | "jsxinc") => Ok(Some(Language::Extendscript)),
                Some("dll") => Ok(Some(Language::Dotnet)),
                Some(_) | None => {
                    let apphost = Utf8Path::new(program.as_str().strip_suffix(env::consts::EXE_SUFFIX).unwrap_or(program.as_str()));
                    let hosted = fs_err::tokio::try_exists(apphost.with_added_extension("runtimeconfig.json")).await?;
                    if hosted { Ok(Some(Language::Dotnet)) } else { search_image(program, compiled).await }
                }
            },
            Self::Attach(AttachTarget::Pid(pid)) => {
                let process = TargetProcess::read(*pid).await?;
                match process.executable.as_deref() {
                    Some(executable) => match search_image(executable, interpreted).await? {
                        Some(language) => Ok(Some(language)),
                        None if process.debugger_pipe().await?.is_some() => Ok(Some(Language::Dotnet)),
                        None => search_image(executable, compiled).await,
                    },
                    None => Ok(None),
                }
            }
        }
    }
}

pub(super) async fn search_image<T>(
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
        let inspect = |(offset, length)| read(&object::File::parse(cache.range(offset, length))?);
        let arches = match kind {
            Some(FileKind::MachOFat32) => Either::Left(Either::Left(MachOFatFile32::parse(&cache).map_err(unreadable)?.arches().iter().map(FatArch::file_range))),
            Some(FileKind::MachOFat64) => Either::Left(Either::Right(MachOFatFile64::parse(&cache).map_err(unreadable)?.arches().iter().map(FatArch::file_range))),
            Some(_) | None => Either::Right(kind.map(|_| (0, size)).into_iter()),
        };
        arches.map(inspect).process_results(|mut images| images.find_map(identity)).map_err(unreadable)
    });
    parsed.await.unwrap_or_else(|joined| panic::resume_unwind(joined.into_panic()))
}

pub(super) fn imports_or_exports<'data>(image: &object::File<'data, ReadCacheRange<'data, fs::File>>, symbol: &[u8]) -> object::Result<Option<()>> {
    let prefix: &[u8] = match image.format() {
        BinaryFormat::MachO => b"_",
        _ => b"",
    };
    let named = |name: NameOrOrdinal<&[u8]>| matches!(name, NameOrOrdinal::Name(name) if name.strip_prefix(prefix) == Some(symbol));
    let exported = image.exports()?.process_results(|mut exports| exports.any(|export| named(export.name())))?;
    let found = exported || image.imports()?.process_results(|mut imports| imports.any(|import| named(import.name())))?;
    Ok(found.then_some(()))
}

pub(super) fn rustc_commit<'data>(image: &object::File<'data, ReadCacheRange<'data, fs::File>>) -> object::Result<Option<String>> {
    let constants = image.sections().filter(|section| matches!(section.kind(), SectionKind::ReadOnlyData | SectionKind::ReadOnlyString));
    let commits = constants.map(|section| {
        let bytes = section.data()?;
        let hashes = memmem::find_iter(bytes, RUSTC).filter_map(|at| bytes.get(at.strict_add(RUSTC.len())..)?.get(..40));
        Ok::<_, object::Error>(hashes.filter(|hash| hash.iter().all(u8::is_ascii_hexdigit)).map(|hash| String::from_utf8_lossy(hash).into_owned()).next())
    });
    commits.process_results(|mut found| found.find_map(identity))
}
