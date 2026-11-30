#![feature(control_flow_into_value, error_reporter, integer_casts, lock_value_accessors, nonpoison_mutex, panic_update_hook, sync_nonpoison, try_blocks_heterogeneous)]

use core::num::NonZero;
use core::ops::ControlFlow;
use core::pin::pin;
use core::time::Duration;
use core::{fmt, future, iter};
use std::error::Report;
use std::io::{self, IsTerminal as _};
use std::sync::Arc;
use std::sync::nonpoison::Mutex;
#[cfg(not(panic = "abort"))]
use std::thread;
use std::time::Instant;
use std::{panic, process};

use anstream::{AutoStream, ColorChoice};
use clap::builder::Styles;
use clap::{CommandFactory, FromArgMatches};
use crossterm::event::{Event, EventStream};
use futures::channel::mpsc::{self, UnboundedSender};
use futures::future::{Either, select};
use futures::stream::{self, LocalBoxStream};
use futures::{Stream, StreamExt as _, executor};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_cli::{CommandError, Failure, Invocation};
use rasm_telemetry::process::Layer;
use ratatui::backend::CrosstermBackend;
use ratatui::layout::Rect;
use ratatui::{Frame, Terminal};
use sysexits::ExitCode;
use tokio::runtime::Builder;
use tokio::task;
use tokio::time::{self, MissedTickBehavior};
use tokio_stream::wrappers::IntervalStream;
use tracing_log::AsLog as _;
use tui_logger::{TuiTracingSubscriberLayer, TuiWidgetState};

use crate::session::{Held, Session};

// --- [TYPES] ---------------------------------------------------------------------------

pub type Effects<P> = UnboundedSender<LocalBoxStream<'static, Result<<P as Program>::Item, <P as Program>::Error>>>;

pub trait Program {
    type Action: Clone + fmt::Display;
    type Item: 'static;
    type Error: Failure + From<CommandError> + From<ScreenError> + Send + 'static;

    const REFRESH: Duration = Duration::from_millis(100);
    const HISTORY: NonZero<usize> = NonZero::new(10_000).unwrap();
    const MODES: &'static [Mode] = &[];

    fn keys(&self) -> &[Binding<Self::Action>] { &[] }

    fn update(&mut self, input: Input<Self::Action, Self::Item>, effects: &Effects<Self>) -> ControlFlow<Result<(), Self::Error>>;

    fn view(&mut self, frame: &mut Frame<'_>, area: Rect, styles: &Styles);
}

#[derive(Clone, Copy, Debug, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Operation {
    Enter,
    #[display("read input from")]
    Read,
    Draw,
    #[cfg(unix)]
    Suspend,
    Leave,
}

#[derive(Clone, Copy, Debug)]
pub enum Mode {
    Mouse,
    Focus,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub enum Input<K, I> {
    Action(K),
    Event(Event),
    Item(I),
    Tick(Instant),
    End,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum ScreenError {
    #[error("cannot {operation} the screen")]
    Terminal { operation: Operation, source: io::Error },
    #[error("cannot {} the screen, standard output is not a terminal", Operation::Draw)]
    Detached,
}

impl From<ScreenError> for ExitCode {
    fn from(value: ScreenError) -> Self {
        match value {
            ScreenError::Terminal { operation: _, source } => source.into(),
            ScreenError::Detached => Self::Usage,
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn run<A, L, P, S>(
    telemetry: rasm_telemetry::process::Program,
    layer: L,
    runtime: impl FnOnce(&A) -> Builder,
    start: impl AsyncFnOnce(Invocation<A>) -> Result<(P, S), NEVec<P::Error>> + Send + 'static,
) -> process::ExitCode
where
    A: CommandFactory + FromArgMatches + Send + 'static,
    L: Layer,
    P: Program,
    S: Stream<Item = Result<P::Item, P::Error>>,
{
    const BATCH: usize = 256;
    let held = Arc::new(Held { lines: Mutex::default(), depth: P::HISTORY });
    rasm_cli::run(telemetry, Arc::clone(&held), TuiTracingSubscriberLayer.and_then(layer), runtime, async move |invocation: Invocation<A>| {
        let styles = match AutoStream::choice(&io::stdout()) {
            ColorChoice::Never => Styles::plain(),
            ColorChoice::Auto | ColorChoice::AlwaysAnsi | ColorChoice::Always => invocation.styles.clone(),
        };
        let (filter, level) = (invocation.filter.clone(), invocation.filter.level().as_log());
        let mut signals = rasm_cli::signals().map_err(|error| NEVec::new(P::Error::from(error)))?;
        tui_logger::set_default_level(tui_logger::LevelFilter::Trace);
        tui_logger::set_buffer_depth(P::HISTORY.get());
        task::spawn_blocking(move || {
            io::stdout().is_terminal().ok_or_else(|| NEVec::new(P::Error::from(ScreenError::Detached)))?;
            let Either::Left((started, _)) = executor::block_on(select(pin!(start(invocation)), signals.next())) else {
                return Ok(ExitCode::TempFail);
            };
            let (program, items) = started?;
            let mut ticks = time::interval(
                const {
                    assert!(!P::REFRESH.is_zero(), "refresh period is zero, set `Program::REFRESH` to a nonzero duration");
                    P::REFRESH
                },
            );
            ticks.set_missed_tick_behavior(MissedTickBehavior::Skip);
            #[cfg(not(panic = "abort"))]
            let owner = thread::current().id();
            let hooked = Arc::clone(&held);
            panic::update_hook(move |hook, info| {
                (cfg_select! {
                    panic = "abort" => true,
                    _ => thread::current().id() == owner,
                })
                .then(|| session::left(P::MODES, &hooked))
                .into_iter()
                .flatten()
                .for_each(|error| tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(&error), "terminal release failed"));
                hook(info);
            });
            let entering = try bikeshed io::Result<Terminal<CrosstermBackend<io::Stdout>>> {
                session::entered(P::MODES, &held)?;
                Terminal::new(CrosstermBackend::new(io::stdout()))?
            };
            let (effects, requested) = mpsc::unbounded();
            let delivered = |item: Result<P::Item, P::Error>| item.map(Input::Item).map_err(Either::Right);
            let mut inputs = pin!(
                stream::select(
                    EventStream::new().map(|event| event.map(Input::Event).map_err(Either::Left)),
                    stream::select(
                        stream::select(items.map(delivered).chain(stream::once(future::ready(Ok(Input::End)))), requested.flatten_unordered(None).map(delivered)),
                        IntervalStream::new(ticks).map(|instant| Ok(Input::Tick(instant.into_std()))),
                    ),
                )
                .take_until(signals.next())
                .ready_chunks(BATCH)
            );
            let (failures, stepped, filter) = match entering {
                Err(source) => (vec![P::Error::from(session::failed(Operation::Enter)(source))], level, filter),
                Ok(terminal) => {
                    let Session {
                        terminal: _,
                        program: _,
                        pane: _,
                        level: stepped,
                        logs: _,
                        filter,
                        effects: _,
                        #[cfg(unix)]
                        held: _,
                        failures,
                    } = executor::block_on_stream(inputs.as_mut())
                        .try_fold(
                            Session {
                                terminal,
                                program,
                                pane: None,
                                level,
                                logs: TuiWidgetState::new().set_default_display_level(level),
                                filter,
                                effects,
                                #[cfg(unix)]
                                held: Arc::clone(&held),
                                failures: Vec::new(),
                            },
                            |session, batch| session::batched(session, batch, &styles),
                        )
                        .into_value();
                    (failures, stepped, filter)
                }
            };
            if stepped != level {
                session::reloaded(&filter, level);
            }
            let status = if inputs.get_ref().is_stopped() { ExitCode::TempFail } else { ExitCode::Ok };
            iter::chain(failures, session::left(P::MODES, &held).map(P::Error::from)).try_into_nonempty_iter().map(NonEmptyIterator::collect::<NEVec<_>>).map_or(Ok(status), Err)
        })
        .await
        .unwrap_or_else(|failure| panic::resume_unwind(failure.into_panic()))
    })
}

mod keymap;
mod session;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use keymap::{Action, Binding, Pane};
