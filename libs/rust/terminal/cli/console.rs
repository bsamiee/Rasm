use core::mem::DropGuard;
use core::pin::pin;
use std::{io, process};

use anstream::AutoStream;
use clap::{CommandFactory, FromArgMatches};
use crossterm::terminal;
use futures::future::{Either, select};
use futures::{Stream, StreamExt as _, executor};
use inquire::InquireError;
use inquire::error::InquireResult;
use minus::MinusError;
use nonempty_collections::NEVec;
use rasm_telemetry::process::{Layer, Program};
use serde::Serialize;
use sysexits::ExitCode;
use tokio::runtime::Builder;
use tokio::task::JoinError;
use tracing_indicatif::filter::{IndicatifFilter, hide_indicatif_span_fields};
use tracing_indicatif::{IndicatifLayer, suspend_tracing_indicatif};
use tracing_subscriber::fmt::format::DefaultFields;
use validated::Validated;

use crate::command::{self, Augmented, Failure, Invocation};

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
    #[error("cannot write row {row}, column `{name}` is outside the CSV header")]
    Column { row: usize, name: String },
    #[error(transparent)]
    Pager(#[from] MinusError),
    #[error(transparent)]
    Prompt(#[from] InquireError),
    #[error("console worker ended")]
    Worker(#[source] JoinError),
}

impl From<OutputError> for ExitCode {
    fn from(value: OutputError) -> Self {
        match value {
            OutputError::Write { source } | OutputError::Pager(MinusError::Draw(source)) | OutputError::Prompt(InquireError::IO(source)) => source.into(),
            OutputError::Encode { .. } | OutputError::Column { .. } | OutputError::Prompt(InquireError::Custom(_)) => Self::DataErr,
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
    crate::worker::blocking(move || suspend_tracing_indicatif(ask)).await.map_err(OutputError::Worker)?.map_err(OutputError::Prompt)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn run<A, L, R, E, S>(program: Program, layer: L, runtime: impl FnOnce(&A) -> Builder, work: impl AsyncFnOnce(Invocation<A>) -> Result<S, NEVec<E>> + Send + 'static) -> process::ExitCode
where
    A: CommandFactory + FromArgMatches + Send + 'static,
    L: Layer,
    R: Serialize,
    E: Failure + From<OutputError> + Send + 'static,
    S: Stream<Item = Result<R, E>>,
{
    let progress = IndicatifLayer::new().with_span_field_formatter(hide_indicatif_span_fields(DefaultFields::new()));
    let (stderr, stdout) = (progress.get_stderr_writer(), progress.get_stdout_writer());
    command::run(
        program,
        stderr,
        progress.with_filter(IndicatifFilter::new(false)).and_then(layer),
        |Augmented { args, .. }| runtime(args),
        async move |invocation, mut signals| {
            let Augmented { options, args } = invocation.args;
            let invocation = Invocation { args, ..invocation };
            crate::worker::blocking(move || {
                let _restore_prompts = DropGuard::new(inquire::Text::new("").render_config, inquire::set_global_render_config);
                inquire::set_global_render_config(theme::prompts(&invocation.styles, AutoStream::choice(&io::stderr())));
                let header = *invocation.styles.get_header();
                let initial_raw = terminal::is_raw_mode_enabled().ok();

                let outcome = match executor::block_on(select(pin!(work(invocation)), signals.next())) {
                    Either::Left((Ok(items), next)) => formats::written(options, header, stdout, pin!(items).take_until(next)),
                    Either::Left((Err(failures), _)) => Err(failures),
                    Either::Right(_) => Ok(ExitCode::TempFail),
                };

                let restored = |raw: bool| raw.then(terminal::disable_raw_mode).transpose().map(drop);
                let cooked = initial_raw.into_iter().filter(|raw| !raw).try_for_each(|_| terminal::is_raw_mode_enabled().and_then(restored));
                outcome.map_or_else(Validated::Fail, Validated::Good).map2(Validated::from(cooked.map_err(|source| E::from(OutputError::Prompt(InquireError::IO(source))))), |status, ()| status).ok()
            })
            .await
            .map_err(OutputError::Worker)?
        },
    )
}
