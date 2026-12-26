use core::mem::DropGuard;
use core::pin::pin;
use std::process::{ExitCode, Termination};
use std::{env, io};

use anstream::AutoStream;
use clap::{CommandFactory, FromArgMatches};
use crossterm::terminal;
use futures::future::{Either, select};
use futures::{FutureExt as _, StreamExt as _, executor};
use inquire::InquireError;
use inquire::error::InquireResult;
use minus::MinusError;
use nonempty_collections::NEVec;
use rasm_processes::signals::Signal;
use rasm_telemetry::process::Layer;
use tokio::runtime::Builder;
use tokio::task::JoinError;
use tracing_indicatif::filter::{IndicatifFilter, hide_indicatif_span_fields};
use tracing_indicatif::{IndicatifLayer, suspend_tracing_indicatif};
use tracing_subscriber::fmt::format::DefaultFields;
use validated::Validated;

use crate::command::{Application, Augmented, Failure, Invocation};

// --- [MODULES] -------------------------------------------------------------------------

mod cells;
mod formats;
mod theme;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum EncodingError {
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Value(#[from] serde_content::Error),
}

#[derive(Debug, thiserror::Error)]
pub enum OutputError {
    #[error("cannot write rows")]
    Write {
        #[from]
        source: io::Error,
    },
    #[error("cannot encode row {row}")]
    Encode { row: usize, source: EncodingError },
    #[error("cannot encode the document")]
    Document(#[source] EncodingError),
    #[error("cannot write row {row}, column `{name}` is outside the CSV header")]
    Column { row: usize, name: String },
    #[error(transparent)]
    Pager(#[from] MinusError),
    #[error(transparent)]
    Prompt(#[from] InquireError),
    #[error("console worker ended")]
    Worker(#[source] JoinError),
}

impl From<OutputError> for sysexits::ExitCode {
    fn from(value: OutputError) -> Self {
        match value {
            OutputError::Write { source } | OutputError::Pager(MinusError::Draw(source)) | OutputError::Prompt(InquireError::IO(source)) => source.into(),
            OutputError::Encode { .. } | OutputError::Document(_) | OutputError::Column { .. } | OutputError::Prompt(InquireError::Custom(_)) => Self::DataErr,
            OutputError::Pager(_) => Self::IoErr,
            OutputError::Prompt(InquireError::NotTTY) => Self::NoInput,
            OutputError::Prompt(InquireError::InvalidConfiguration(_)) => Self::Software,
            OutputError::Worker(_) | OutputError::Prompt(InquireError::OperationCanceled | InquireError::OperationInterrupted) => Self::TempFail,
        }
    }
}

impl<E> From<OutputError> for NEVec<E>
where E: From<OutputError>
{
    fn from(value: OutputError) -> Self { Self::new(E::from(value)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub async fn prompt<T>(ask: impl FnOnce() -> InquireResult<T> + Send + 'static) -> Result<T, OutputError>
where T: Send + 'static {
    rasm_processes::blocking(move || suspend_tracing_indicatif(ask)).await.map_err(OutputError::Worker)?.map_err(OutputError::Prompt)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn run<A, T, E>(
    Application { telemetry, layer, executor }: Application<impl FnOnce(&A) -> Builder, impl Layer>,
    work: impl AsyncFnOnce(Invocation<A>, Output) -> Result<T, NEVec<E>> + Send + 'static,
) -> ExitCode
where
    A: CommandFactory + FromArgMatches + Send + 'static,
    T: Termination,
    E: Failure + From<OutputError> + Send + 'static,
{
    let progress = IndicatifLayer::new().with_span_field_formatter(hide_indicatif_span_fields(DefaultFields::new()));
    let stderr = progress.get_stderr_writer();
    Application { telemetry, layer: progress.with_filter(IndicatifFilter::new(false)).and_then(layer), executor: |Augmented { args, .. }: &Augmented<Options, A>| executor(args) }.dispatch(
        env::args_os(),
        stderr,
        async move |invocation, signals| {
            let Augmented { options, args } = invocation.args;
            let invocation = Invocation { args, ..invocation };
            rasm_processes::blocking(move || {
                let _restore_prompts = DropGuard::new(inquire::Text::new("").render_config, inquire::set_global_render_config);
                inquire::set_global_render_config(theme::prompts(&invocation.styles, AutoStream::choice(&io::stderr())));
                let initial_raw = terminal::is_raw_mode_enabled().ok();

                let output = options.open(&invocation.styles, signals.into_future().map(|(signal, _)| signal));
                let stop = output.stop.clone();
                let outcome = match executor::block_on(select(pin!(work(invocation, output)), stop.clone())) {
                    Either::Left((outcome, _)) => outcome.map(Termination::report),
                    Either::Right(_) => Ok(ExitCode::SUCCESS),
                };

                let restored = |raw: bool| raw.then(terminal::disable_raw_mode).transpose().map(drop);
                let cooked = initial_raw.into_iter().filter(|raw| !raw).try_for_each(|_| terminal::is_raw_mode_enabled().and_then(restored));
                outcome
                    .map_or_else(Validated::Fail, Validated::Good)
                    .map2(Validated::from(cooked.map_err(|source| E::from(OutputError::Prompt(InquireError::IO(source))))), |status, ()| stop.peek().copied().flatten().map_or(status, Signal::report))
                    .ok()
            })
            .await
            .map_err(OutputError::Worker)?
        },
    )
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use formats::{Format, Options, Output, Paging};
