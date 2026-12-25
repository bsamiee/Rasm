use core::error::Error;
use core::str::FromStr as _;
use core::{convert, iter};
use std::error::Report;
use std::ffi::{OsStr, OsString};
#[cfg(windows)]
use std::os::windows::process::ExitCodeExt as _;
use std::path::{Path, PathBuf};
use std::process::{ExitCode, Termination};
use std::sync::{Arc, OnceLock};
use std::{env, io};

use camino::Utf8PathBuf;
use clap::builder::{CommandExt, Resettable, Styles};
use clap::error::ErrorKind;
use clap::parser::ValueSource;
use clap::{Arg, ArgMatches, Args, Command, CommandFactory, FromArgMatches, Parser, ValueHint, value_parser};
use clap_complete::CompleteEnv;
use enum_map::EnumMap;
use etcetera::base_strategy::{BaseStrategy, Xdg, choose_native_strategy};
use futures::stream::{self, StreamExt};
use futures_core::stream::BoxStream;
use heck::ToShoutySnakeCase as _;
use itertools::{Either, Itertools as _};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use rasm_telemetry::process::{self, Filter, Layer, Lenient, MakeWriter, Program, Refusal, Variable};
use strum::VariantArray as _;
use tokio::runtime::Builder;
#[cfg(unix)]
use tokio::signal::unix::{SignalKind, signal};
#[cfg(windows)]
use tokio::signal::windows::{ctrl_break, ctrl_c, ctrl_close, ctrl_logoff, ctrl_shutdown};
#[cfg(unix)]
use tokio_stream::wrappers::SignalStream;
#[cfg(windows)]
use windows::Win32::Foundation::STATUS_CONTROL_C_EXIT;

// --- [VALUES] --------------------------------------------------------------------------

const MANUAL: &str = "manual";

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Failure = Error + Into<sysexits::ExitCode> + 'static;

// --- [PROCESS_EXIT]

#[derive(Clone, Copy, Debug)]
pub struct ExitStatus(pub fn(sysexits::ExitCode) -> ExitCode);

impl Default for ExitStatus {
    fn default() -> Self { Self(ExitCode::from) }
}

impl CommandExt for ExitStatus {}

#[derive(Clone, Copy, Debug, PartialEq, Eq, derive_more::Display, strum::VariantArray)]
#[display(rename_all = "lowercase")]
pub enum Signal {
    Interrupt,
    #[cfg(unix)]
    Terminate,
    #[cfg(unix)]
    Hangup,
    #[cfg(windows)]
    Break,
    #[cfg(windows)]
    Close,
    #[cfg(windows)]
    Logoff,
    #[cfg(windows)]
    Shutdown,
}

impl Signal {
    #[must_use]
    pub const fn status(self) -> i32 {
        cfg_select! {
            unix => 128 + self.kind().as_raw_value(),
            windows => match self {
                Self::Interrupt | Self::Break | Self::Close | Self::Logoff | Self::Shutdown => STATUS_CONTROL_C_EXIT.0,
            },
        }
    }

    #[cfg(unix)]
    const fn kind(self) -> SignalKind {
        match self {
            Self::Interrupt => SignalKind::interrupt(),
            Self::Terminate => SignalKind::terminate(),
            Self::Hangup => SignalKind::hangup(),
        }
    }

    fn arrivals(self) -> io::Result<BoxStream<'static, Self>> {
        cfg_select! {
            unix => signal(self.kind()).map(|arrivals| SignalStream::new(arrivals).map(move |()| self).boxed()),
            windows => {{
                macro_rules! arrivals {
                    ($kind:ident) => {{
                        let mut arrivals = $kind()?;
                        Ok(stream::poll_fn(move |context| arrivals.poll_recv(context)).map(move |()| self).boxed())
                    }};
                }
                match self {
                    Self::Interrupt => arrivals!(ctrl_c),
                    Self::Break => arrivals!(ctrl_break),
                    Self::Close => arrivals!(ctrl_close),
                    Self::Logoff => arrivals!(ctrl_logoff),
                    Self::Shutdown => arrivals!(ctrl_shutdown),
                }
            }},
        }
    }
}

impl Termination for Signal {
    fn report(self) -> ExitCode {
        cfg_select! {
            unix => u8::try_from(self.status()).map_or(ExitCode::FAILURE, ExitCode::from),
            windows => ExitCode::from_raw(self.status().cast_unsigned()),
        }
    }
}

// --- [FOLDERS]

#[derive(Clone, Copy, Debug, PartialEq, Eq, strum::Display, strum::IntoStaticStr, enum_map::Enum)]
#[strum(serialize_all = "lowercase")]
pub enum Artifact {
    Log,
    Image,
    Video,
    Audio,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, derive_more::Display, enum_map::Enum, strum::EnumDiscriminants)]
#[display(rename_all = "lowercase")]
#[strum_discriminants(name(Root), derive(derive_more::Display, enum_map::Enum), display(rename_all = "lowercase"))]
pub enum Folder {
    #[display("{_0}")]
    Output(Artifact),
    Config,
    Cache,
    State,
    Runtime,
}

impl Folder {
    #[must_use]
    pub fn nested(self, mut root: Utf8PathBuf) -> Utf8PathBuf {
        match self {
            Self::Output(artifact) => {
                root.push(<&str>::from(artifact));
                root
            }
            Self::Config | Self::Cache | Self::State | Self::Runtime => root,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum BaseDirectories {
    #[default]
    Native,
    Xdg,
}

impl BaseDirectories {
    #[must_use]
    pub fn folder(self, program: &str, folder: Folder) -> Option<Utf8PathBuf> {
        let base: Box<dyn BaseStrategy> = match self {
            Self::Native => Box::new(choose_native_strategy().ok()?),
            Self::Xdg => Box::new(Xdg::new().ok()?),
        };
        let path = match (folder, base.state_dir()) {
            (Folder::Output(Artifact::Log) | Folder::State, Some(state)) => state.join(program),
            (Folder::Output(Artifact::Log), None) => cfg_select! {
                windows => base.cache_dir().join(program).join("logs"),
                _ => base.home_dir().join("Library").join("Logs").join(program),
            },
            (Folder::Output(artifact @ (Artifact::Image | Artifact::Video | Artifact::Audio)), _) => base.cache_dir().join(program).join(<&str>::from(artifact)),
            (Folder::Config, Some(_)) => base.config_dir().join(program),
            (Folder::State, None) if cfg!(windows) => base.cache_dir().join(program),
            (Folder::Config | Folder::State, None) => base.data_dir().join(program),
            (Folder::Cache, _) => base.cache_dir().join(program),
            (Folder::Runtime, _) => base.runtime_dir().unwrap_or_else(|| base.cache_dir()).join(program),
        };
        Utf8PathBuf::from_path_buf(path).ok()
    }
}

impl CommandExt for BaseDirectories {}

// --- [ARGUMENTS]

#[derive(Clone)]
struct Manual(Arc<OnceLock<Utf8PathBuf>>);

impl clap::builder::TypedValueParser for Manual {
    type Value = Utf8PathBuf;

    fn parse_ref(&self, cmd: &Command, arg: Option<&Arg>, value: &OsStr) -> Result<Self::Value, clap::Error> {
        let path = Utf8PathBuf::from_str.parse_ref(cmd, arg, value)?;
        _ = self.0.get_or_init(|| path);
        Err(clap::Error::new(ErrorKind::DisplayHelp).with_cmd(cmd))
    }
}

#[derive(Args)]
#[group(skip)]
#[command(next_help_heading = "Process")]
struct Named {
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "DIRECTORY", value_hint = ValueHint::DirPath, value_parser = Lenient(Utf8PathBuf::from_str))]
    #[arg(help = "Folder of logs, images, video, and audio, each kind in its own subfolder, default the program's own per-user log folder and its cache folder by kind")]
    output_dir: Option<Result<Option<Utf8PathBuf>, Refusal>>,
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "DIRECTORY", value_hint = ValueHint::DirPath, value_parser = Lenient(Utf8PathBuf::from_str))]
    #[arg(help = "Folder of configuration files, default the per-user configuration folder")]
    config_dir: Option<Result<Option<Utf8PathBuf>, Refusal>>,
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "DIRECTORY", value_hint = ValueHint::DirPath, value_parser = Lenient(Utf8PathBuf::from_str))]
    #[arg(help = "Folder of cached files, default the per-user cache folder")]
    cache_dir: Option<Result<Option<Utf8PathBuf>, Refusal>>,
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "DIRECTORY", value_hint = ValueHint::DirPath, value_parser = Lenient(Utf8PathBuf::from_str))]
    #[arg(help = "Folder of kept state, default the per-user state folder")]
    state_dir: Option<Result<Option<Utf8PathBuf>, Refusal>>,
    #[arg(long, global = true, add = Variable::Prefixed, value_name = "DIRECTORY", value_hint = ValueHint::DirPath, value_parser = Lenient(Utf8PathBuf::from_str))]
    #[arg(help = "Folder of sockets and locks, default the per-user runtime folder")]
    runtime_dir: Option<Result<Option<Utf8PathBuf>, Refusal>>,

    #[command(flatten)]
    telemetry: process::Options,
}

#[derive(Args)]
#[group(skip)]
struct Options {
    #[command(flatten)]
    color: colorchoice_clap::Color,
    #[command(flatten)]
    named: Named,
}

#[derive(Debug)]
pub struct Augmented<O, P> {
    pub options: O,
    pub args: P,
}

impl<O, P> CommandFactory for Augmented<O, P>
where
    O: Args,
    P: CommandFactory,
{
    fn command() -> Command { augmented(P::command(), O::augment_args) }

    fn command_for_update() -> Command { augmented(P::command_for_update(), O::augment_args_for_update) }
}

impl<O, P> FromArgMatches for Augmented<O, P>
where
    O: FromArgMatches,
    P: FromArgMatches,
{
    fn from_arg_matches(matches: &ArgMatches) -> Result<Self, clap::Error> { Self::from_arg_matches_mut(&mut matches.clone()) }

    fn from_arg_matches_mut(matches: &mut ArgMatches) -> Result<Self, clap::Error> { Ok(Self { options: O::from_arg_matches_mut(matches)?, args: P::from_arg_matches_mut(matches)? }) }

    fn update_from_arg_matches(&mut self, matches: &ArgMatches) -> Result<(), clap::Error> { self.update_from_arg_matches_mut(&mut matches.clone()) }

    fn update_from_arg_matches_mut(&mut self, matches: &mut ArgMatches) -> Result<(), clap::Error> {
        self.options.update_from_arg_matches_mut(matches)?;
        self.args.update_from_arg_matches_mut(matches)
    }
}

impl<O, P> Parser for Augmented<O, P>
where
    O: Args,
    P: CommandFactory + FromArgMatches,
{
}

#[derive(Debug)]
pub struct Invocation<A> {
    pub args: A,
    pub executable: PathBuf,
    pub styles: Styles,
    pub folders: EnumMap<Folder, Option<Utf8PathBuf>>,

    pub filter: Filter,
    pub parent: opentelemetry::Context,

    pub settings: Vec<(OsString, OsString)>,
    pub export: Vec<(OsString, OsString)>,
}

#[derive(Debug, derive_more::Display)]
pub enum Operation {
    #[display("start async runtime")]
    Runtime,
    #[display("read this executable")]
    Executable,
    #[display("listen for shutdown signals")]
    Signal,
    #[display("write man pages into {_0}")]
    Manual(Utf8PathBuf),
}

#[derive(Debug, thiserror::Error)]
pub enum InvocationError {
    #[error("cannot {operation}")]
    Io { operation: Operation, source: io::Error },
    #[error(transparent)]
    File(#[from] io::Error),
    #[error("platform names no per-user {folder} folder, set --{}-dir", Root::from(.folder))]
    Folder { folder: Folder },
}

impl From<InvocationError> for sysexits::ExitCode {
    fn from(value: InvocationError) -> Self {
        match value {
            InvocationError::Io { source, .. } | InvocationError::File(source) => source.into(),
            InvocationError::Folder { .. } => Self::Config,
        }
    }
}

impl From<InvocationError> for NEVec<InvocationError> {
    fn from(value: InvocationError) -> Self { Self::new(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn augmented(program: Command, augment: impl FnOnce(Command) -> Command) -> Command {
    let (about, long_about) = (program.get_about().cloned(), program.get_long_about().cloned());
    augment(program).about(Resettable::from(about)).long_about(Resettable::from(long_about))
}

fn environment(command: &Command, matches: &ArgMatches) -> (Vec<(OsString, OsString)>, Vec<(OsString, OsString)>) {
    let mut globals = std::collections::HashSet::new();
    iter::successors(Some((command, matches)), |(command, values)| {
        let (name, values) = values.subcommand()?;
        command.find_subcommand(name).map(|command| (command, values))
    })
    .flat_map(|(command, values)| command.get_arguments().map(move |arg| (arg, values)))
    .filter_map(|(argument, matches)| {
        let (id, variable) = (argument.get_id(), argument.get_env()?);
        matches!(matches.value_source(id.as_str()), Some(ValueSource::CommandLine | ValueSource::EnvVariable)).then_some(())?;
        (!argument.is_global_set() || globals.insert(id)).then_some(())?;
        let route: fn(_) -> Either<_, _> = match argument.get::<Variable>() {
            Some(Variable::Standard) => {
                variable.to_str().is_some_and(process::Options::exported).then_some(())?;
                Either::Left
            }
            Some(Variable::Prefixed) | None => Either::Right,
        };
        let values = matches.get_raw(id.as_str())?;
        let values = match argument.get_value_delimiter() {
            Some(delimiter) => Either::Left(iter::once(Vec::from_iter(values).join(OsStr::new(delimiter.encode_utf8(&mut [0; char::MAX_LEN_UTF8]))))),
            None => Either::Right(values.map(OsStr::to_owned)),
        };
        Some(values.map(move |value| route((variable.to_owned(), value))))
    })
    .flatten()
    .partition_map(convert::identity)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn run<A, W, L, T, E>(
    program: Program,
    stderr: W,
    layer: L,
    runtime: impl FnOnce(&A) -> Builder,
    work: impl AsyncFnOnce(Invocation<A>, BoxStream<'static, Signal>) -> Result<T, NEVec<E>>,
) -> ExitCode
where
    A: CommandFactory + FromArgMatches,
    W: MakeWriter,
    L: Layer,
    T: Termination,
    E: Failure,
{
    fn class<F>(failures: NEVec<F>) -> sysexits::ExitCode
    where F: Into<sysexits::ExitCode> {
        failures.into_nonempty_iter().next().0.into()
    }

    let factory = || {
        fn prefixed(command: Command, prefix: &str) -> Command {
            command
                .mut_args(|argument| match argument.get::<Variable>() {
                    Some(Variable::Prefixed) => {
                        let key = argument.get_id().as_str().to_shouty_snake_case();
                        argument.env(format!("{prefix}_{key}"))
                    }
                    Some(Variable::Standard) | None => argument,
                })
                .mut_subcommands(|command| prefixed(command, prefix))
        }
        let command = Augmented::<Options, A>::command();
        let command = if command.is_multicall_set() { command.multicall(false).no_binary_name(true).display_name("") } else { command };
        let command = command.arg(
            Arg::new(MANUAL).long(MANUAL).global(true).value_name("DIRECTORY").value_hint(ValueHint::DirPath).help("Write man pages into DIRECTORY and exit").value_parser(value_parser!(Utf8PathBuf)),
        );
        let prefix = command.get_name().to_shouty_snake_case();
        prefixed(command, &prefix)
    };
    CompleteEnv::with_factory(factory).complete();

    let manual = Arc::new(OnceLock::new());
    let mut command = factory().mut_arg(MANUAL, |arg| arg.value_parser(Manual(manual.clone())));
    let arguments = env::args_os().collect::<Vec<_>>();
    let arguments = match arguments.as_slice() {
        [called, rest @ ..] if command.is_no_binary_name_set() => {
            let called = Path::new(called);
            let applet = cfg_select! {
                windows => called.file_stem(),
                _ => called.file_name(),
            };
            iter::chain(applet, rest.iter().map(OsString::as_os_str)).collect::<Vec<_>>()
        }
        arguments => arguments.iter().map(OsString::as_os_str).collect(),
    };
    let ExitStatus(status) = command.get().copied().unwrap_or_default();
    let directories = command.get::<BaseDirectories>().copied().unwrap_or_default();
    let printed = |error: &clap::Error, printed: ExitCode| error.print().map_or_else(|source| status(source.into()), |()| printed);
    let exited = |error: &clap::Error| printed(error, if error.use_stderr() { status(sysexits::ExitCode::Usage) } else { ExitCode::SUCCESS });
    let started = command.try_get_matches_from_mut(arguments).map_err(|error| match manual.get() {
        Some(directory) => Either::Left(directory.clone()),
        None => Either::Right(exited(&error)),
    });
    let reported = |error: InvocationError| printed(&clap::Error::raw(ErrorKind::Io, format_args!("{}\n", Report::new(&error))).with_cmd(&command), status(error.into()));
    let written = |directory: Utf8PathBuf| {
        try bikeshed Result<(), InvocationError> {
            fs_err::create_dir_all(&directory).map_err(InvocationError::File)?;
            let mut documented = factory().disable_help_subcommand(true);
            documented.build();
            let applets = documented.is_no_binary_name_set().then(|| documented.get_subcommands().cloned().collect());
            applets
                .unwrap_or_else(|| vec![documented])
                .into_iter()
                .try_for_each(|page| clap_mangen::generate_to(page, &directory))
                .map_err(|source| InvocationError::Io { operation: Operation::Manual(directory), source })?
        }
        .map_or_else(reported, |()| ExitCode::SUCCESS)
    };

    let finished = try bikeshed Result<ExitCode, ExitCode> {
        let mut matches = started.map_err(|action| action.either(written, convert::identity))?;
        let (export, settings) = environment(&command, &matches);
        let Augmented { options: Options { color, named: Named { output_dir, config_dir, cache_dir, state_dir, runtime_dir, telemetry } }, args } =
            Augmented::<Options, A>::from_arg_matches_mut(&mut matches).map_err(|error| exited(&error.format(&mut command.clone())))?;
        color.write_global();

        let executable = env::current_exe().map_err(|source| reported(InvocationError::Io { operation: Operation::Executable, source }))?;
        let runtime = runtime(&args).enable_all().build().map_err(|source| reported(InvocationError::Io { operation: Operation::Runtime, source }))?;
        let chosen = EnumMap::<Root, _>::from_array([output_dir, config_dir, cache_dir, state_dir, runtime_dir].map(|row| row.transpose().map(Option::flatten)));
        let folders = EnumMap::from_fn(|folder: Folder| {
            chosen[Root::from(folder)].as_ref().ok().and_then(Option::as_ref).map(|root| folder.nested(root.clone())).or_else(|| directories.folder(command.get_name(), folder))
        });

        let (log, styles) = (folders[Folder::Output(Artifact::Log)].clone(), command.get_styles().clone());
        let program = Program { refused: program.refused.into_iter().chain(chosen.into_values().filter_map(Result::err)).collect(), ..program };
        runtime.block_on(async {
            match Signal::VARIANTS.iter().copied().map(Signal::arrivals).collect::<Result<stream::SelectAll<_>, _>>().map(StreamExt::boxed) {
                Ok(signals) => telemetry
                    .instrumented(&command, program, log, stderr, layer, async |filter, parent| work(Invocation { args, executable, styles, folders, filter, parent, settings, export }, signals).await)
                    .await
                    .map_or_else(|failures| status(failures.either(class, class)), Termination::report),
                Err(source) => reported(InvocationError::Io { operation: Operation::Signal, source }),
            }
        })
    };
    finished.unwrap_or_else(convert::identity)
}
