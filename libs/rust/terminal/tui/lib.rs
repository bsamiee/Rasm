#![feature(control_flow_into_value, current_thread_id, error_reporter, integer_casts, lock_value_accessors, nonpoison_mutex, panic_update_hook, sync_nonpoison)]

use core::num::NonZero;
use core::ops::ControlFlow;
use core::pin::pin;
use core::time::Duration;
use core::{convert, fmt, future, iter};
use std::error::Report;
use std::io::{self, IsTerminal as _};
use std::sync::nonpoison::Mutex;
use std::sync::{Arc, OnceLock};
use std::time::Instant;
use std::{panic, process, thread};

use anstream::{AutoStream, ColorChoice};
use clap::builder::Styles;
use clap::{CommandFactory, FromArgMatches};
use crossterm::event::{Event, EventStream};
use futures::future::{Either, select};
use futures::{FutureExt as _, StreamExt as _, executor, stream};
use futures_channel::mpsc::{self, SendError, UnboundedSender};
use futures_core::Stream;
use futures_core::stream::{BoxStream, LocalBoxStream};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_cli::{Failure, Invocation};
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

pub trait Program {
    type Action: Clone + fmt::Display;
    type Item: 'static;
    type Error: Failure + From<ScreenError> + Send + 'static;

    const REFRESH: Duration = Duration::from_millis(100);
    const HISTORY: NonZero<usize> = NonZero::new(10_000).unwrap();
    const MODES: &'static [Mode] = &[];

    fn keys(&self) -> &[Binding<Self::Action>] { &[] }

    fn update(&mut self, input: Input<Self::Action, Self::Item>, effects: &Effects<Self::Item, Self::Error>) -> ControlFlow<Result<(), Self::Error>>;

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
    #[error("cannot start an effect, the session has ended")]
    Ended { source: SendError },
}

impl From<ScreenError> for ExitCode {
    fn from(value: ScreenError) -> Self {
        match value {
            ScreenError::Terminal { source, .. } => source.into(),
            ScreenError::Detached => Self::Usage,
            ScreenError::Ended { .. } => Self::Software,
        }
    }
}

#[derive(derive_more::Debug)]
pub struct Effects<I, E>(UnboundedSender<LocalBoxStream<'static, Result<I, E>>>);

impl<I, E> Effects<I, E> {
    pub fn spawn(&self, effect: impl Stream<Item = Result<I, E>> + 'static) -> Result<(), ScreenError> {
        self.0.unbounded_send(effect.boxed_local()).map_err(|source| ScreenError::Ended { source: source.into_send_error() })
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
    let held = Arc::new(Held { lines: Mutex::default(), depth: P::HISTORY, owner: OnceLock::new() });
    let hooked = held.clone();
    panic::update_hook(move |hook, info| {
        (cfg!(panic = "abort") || hooked.owner.get() == Some(&thread::current_id()))
            .then_some(())
            .into_iter()
            .flat_map(|()| session::left(P::MODES, &hooked))
            .for_each(|error| tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(&error), "terminal release failed"));
        hook(info);
    });
    rasm_cli::run(telemetry, held.clone(), TuiTracingSubscriberLayer.and_then(layer), runtime, move |invocation: Invocation<A>, mut signals: BoxStream<'static, ()>| {
        task::spawn_blocking(move || {
            let styles = match AutoStream::choice(&io::stdout()) {
                ColorChoice::Never => Styles::plain(),
                ColorChoice::Auto | ColorChoice::AlwaysAnsi | ColorChoice::Always => invocation.styles.clone(),
            };
            let (filter, level) = (invocation.filter.clone(), invocation.filter.level().as_log());
            tui_logger::set_default_level(tui_logger::LevelFilter::Trace);
            tui_logger::set_buffer_depth(P::HISTORY.get());
            held.owner.get_or_init(thread::current_id);
            let started = match io::stdout().is_terminal().then(|| executor::block_on(select(Box::pin(start(invocation)), signals.next()))) {
                None => Err(Err(NEVec::new(P::Error::from(ScreenError::Detached)))),
                Some(Either::Left((started, _))) => started.map_err(Err),
                Some(Either::Right(_)) => Err(Ok(ExitCode::TempFail)),
            };
            let (program, items) = started?;
            let mut ticks = time::interval(
                const {
                    assert!(!P::REFRESH.is_zero(), "refresh period is zero, set `Program::REFRESH` to a nonzero duration");
                    P::REFRESH
                },
            );
            ticks.set_missed_tick_behavior(MissedTickBehavior::Skip);
            let entering = session::entered(P::MODES, &held).and_then(|()| Terminal::new(CrosstermBackend::new(io::stdout())));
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
            let failures = match entering {
                Err(source) => vec![P::Error::from(session::failed(Operation::Enter)(source))],
                Ok(terminal) =>
                    executor::block_on_stream(inputs.as_mut())
                        .try_fold(
                            Session {
                                terminal,
                                program,
                                pane: None,
                                level,
                                logs: TuiWidgetState::new().set_default_display_level(level),
                                filter: filter.clone(),
                                styles,
                                effects: Effects(effects),
                                #[cfg(unix)]
                                held: held.clone(),
                                failures: Vec::new(),
                            },
                            session::batched,
                        )
                        .into_value()
                        .failures,
            };
            session::reloaded(&filter, level);
            let status = if inputs.get_ref().is_stopped() { ExitCode::TempFail } else { ExitCode::Ok };
            Ok::<_, Result<_, NEVec<P::Error>>>(
                iter::chain(failures, session::left(P::MODES, &held).map(P::Error::from)).try_into_nonempty_iter().map(NonEmptyIterator::collect::<NEVec<_>>).map_or(Ok(status), Err),
            )
        })
        .map(|joined| joined.map_or_else(|failure| panic::resume_unwind(failure.into_panic()), |outcome| outcome.unwrap_or_else(convert::identity)))
    })
}

mod keymap;
mod session;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use keymap::{Action, Binding, Pane};
