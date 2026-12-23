use core::convert::identity;
use core::iter;
use core::ops::ControlFlow;
use std::error::Report;
use std::{env, fs, panic};

use camino::{Utf8Path, Utf8PathBuf};
use futures::future::OptionFuture;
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
use super::target::{AttachTarget, Launch, LaunchTarget, Target};
use crate::errors::{DerangError, Fault};

// --- [VALUES] --------------------------------------------------------------------------

pub(super) const NODE_START: &[u8] = cfg_select! {
    windows => b"?Start@node@@YAHHQEAPEAD@Z",
    unix => b"_ZN4node5StartEiPPc",
};
pub(super) const PYTHON_MAIN: &[u8] = b"Py_BytesMain";
pub(super) const RUSTC: &str = "/rustc/";

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Images {
    executable: Utf8PathBuf,
    cache: ReadCache<fs::File>,
    kind: Option<FileKind>,
    size: u64,
}

impl Images {
    pub(super) fn find<T>(&self, inspect: impl for<'data> Fn(&object::File<'data, ReadCacheRange<'data, fs::File>>) -> object::Result<Option<T>>) -> Result<Option<T>, DerangError> {
        let Self { executable, cache, kind, size } = self;
        let unreadable = |source| DerangError::from(Fault::Object { program: executable.clone(), source });
        let arches = match kind {
            Some(FileKind::MachOFat32) => Either::Left(Either::Left(MachOFatFile32::parse(cache).map_err(unreadable)?.arches().iter().map(FatArch::file_range))),
            Some(FileKind::MachOFat64) => Either::Left(Either::Right(MachOFatFile64::parse(cache).map_err(unreadable)?.arches().iter().map(FatArch::file_range))),
            Some(_) | None => Either::Right(kind.map(|_| (0, *size)).into_iter()),
        };
        arches.map(|(offset, length)| inspect(&object::File::parse(cache.range(offset, length))?)).process_results(|mut images| images.find_map(identity)).map_err(unreadable)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LANGUAGE_DETECTION]

impl Target {
    pub(crate) async fn language(&self, process: Option<&TargetProcess>) -> Result<Option<Language>, DerangError> {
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
                Some(_) | None => program_language(program).await,
            },
            Self::Attach(AttachTarget::Pid(pid)) => process_language(process.ok_or(Fault::Gone { pid: *pid })?).await,
        }
    }
}

async fn program_language(program: &Utf8Path) -> Result<Option<Language>, DerangError> {
    let apphost = Utf8Path::new(program.as_str().strip_suffix(env::consts::EXE_SUFFIX).unwrap_or(program.as_str()));
    let hosted = fs_err::tokio::try_exists(apphost.with_added_extension("runtimeconfig.json")).await?;
    match hosted.then_some(Language::Dotnet) {
        Some(language) => Ok(Some(language)),
        None => inspect_images(program, |images| images.find(compiled)).await,
    }
}

async fn process_language(process: &TargetProcess) -> Result<Option<Language>, DerangError> {
    let inspect = |images: &Images| {
        let runtime = images.find(|image| find_symbol(image, &[(NODE_START, Language::Javascript), (PYTHON_MAIN, Language::Python)]))?;
        Ok(runtime.map_or_else(|| Either::Right(images.find(compiled)), Either::Left))
    };
    let images = OptionFuture::from(process.executable.as_deref().map(|executable| inspect_images(executable, inspect))).await.transpose()?;
    match images {
        Some(Either::Left(language)) => Ok(Some(language)),
        Some(Either::Right(_)) if process.debugger_pipe().await?.is_some() => Ok(Some(Language::Dotnet)),
        Some(Either::Right(native)) => native,
        None => Ok(None),
    }
}

fn compiled<'data>(image: &object::File<'data, ReadCacheRange<'data, fs::File>>) -> object::Result<Option<Language>> {
    let swift = image.sections().map(|section| Ok::<_, object::Error>(section.name()?.contains("swift5_").then_some(Language::Swift))).process_results(|mut sections| sections.find_map(identity))?;
    swift.map_or_else(|| rustc_commit(image).map(|commit| commit.map_or(Language::Cpp, |_| Language::Rust)), Ok).map(Some)
}

// --- [OBJECT_INSPECTION]

pub(super) async fn inspect_images<T>(executable: &Utf8Path, inspect: impl FnOnce(&Images) -> Result<T, DerangError> + Send + 'static) -> Result<T, DerangError>
where T: Send + 'static {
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
        inspect(&Images { executable, cache, kind, size })
    });
    parsed.await.unwrap_or_else(|joined| panic::resume_unwind(joined.into_panic()))
}

pub(super) fn find_symbol<'data, T>(image: &object::File<'data, ReadCacheRange<'data, fs::File>>, symbols: &[(&[u8], T)]) -> object::Result<Option<T>>
where T: Copy {
    let prefix: &[u8] = match image.format() {
        BinaryFormat::MachO => b"_",
        _ => b"",
    };
    let rank = |symbol: NameOrOrdinal<&[u8]>| {
        let raw = match symbol {
            NameOrOrdinal::Name(name) => name.strip_prefix(prefix),
            NameOrOrdinal::Ordinal(_) => None,
        };
        raw.and_then(|name| symbols.iter().position(|(wanted, _)| name == *wanted))
    };
    let exported = image.exports()?.process_results(|exports| best_rank(exports.filter_map(|export| rank(export.name()))))?;
    let found = match exported {
        Some(0) => exported,
        _ => {
            let imported = image.imports()?.process_results(|imports| best_rank(imports.filter_map(|import| rank(import.name()))))?;
            iter::chain(exported, imported).min()
        }
    };
    Ok(found.and_then(|position| symbols.get(position)).map(|(_, evidence)| *evidence))
}

fn best_rank(mut ranks: impl Iterator<Item = usize>) -> Option<usize> {
    let rank = ranks.try_fold(usize::MAX, |seen, rank| match rank {
        0 => ControlFlow::Break(rank),
        _ => ControlFlow::Continue(seen.min(rank)),
    });
    match rank {
        ControlFlow::Break(rank) | ControlFlow::Continue(rank) => (rank != usize::MAX).then_some(rank),
    }
}

pub(super) fn rustc_commit<'data>(image: &object::File<'data, ReadCacheRange<'data, fs::File>>) -> object::Result<Option<String>> {
    let constants = image.sections().filter(|section| matches!(section.kind(), SectionKind::ReadOnlyData | SectionKind::ReadOnlyString));
    let commits = constants.map(|section| {
        let bytes = section.data()?;
        let mut hashes = memmem::find_iter(bytes, RUSTC).filter_map(|at| bytes.get(at.strict_add(RUSTC.len())..)?.get(..40));
        Ok::<_, object::Error>(hashes.find(|hash| hash.iter().all(u8::is_ascii_hexdigit)).map(|hash| String::from_utf8_lossy(hash).into_owned()))
    });
    commits.process_results(|mut found| found.find_map(identity))
}
