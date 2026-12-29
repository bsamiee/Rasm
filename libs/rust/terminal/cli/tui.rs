use core::fmt;
use core::num::NonZero;
use core::ops::ControlFlow;
use core::pin::pin;
use core::time::Duration;
use std::env;
use std::io::{self, IsTerminal as _};
use std::process::{ExitCode, Termination as _};
use std::sync::Arc;
use std::time::Instant;

use anstream::{AutoStream, ColorChoice};
use clap::builder::Styles;
use clap::{CommandFactory, FromArgMatches};
use crossterm::event::Event;
use futures::future::{Either, select};
use futures::{StreamExt as _, executor};
use futures_channel::mpsc::{SendError, UnboundedSender};
use futures_core::Stream;
use futures_core::stream::{BoxStream, LocalBoxStream};
use nonempty_collections::NEVec;
use rasm_processes::signals::Signal;
use rasm_telemetry::process::Layer;
use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use tokio::runtime::Builder;
use tokio::task::JoinError;
use tracing_log::AsLog as _;
use tui_logger::TuiTracingSubscriberLayer;

use self::session::Held;
use crate::command::{Application, Failure, Invocation};

// --- [MODULES] -------------------------------------------------------------------------

mod keymap;
mod session;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Program {
    type Action: Clone + fmt::Display;
    type Item: 'static;
    type Error: Failure + From<ScreenError> + Send + 'static;

    const REFRESH: Duration = Duration::from_millis(100);
    const BATCH: NonZero<usize> = NonZero::new(256).unwrap();
    const HISTORY: NonZero<usize> = NonZero::new(10_000).unwrap();
    const MODES: &'static [Mode] = &[];

    fn keys(&self) -> &[Binding<Self::Action>] { &[] }

    fn update(&mut self, input: Input<Self::Action, Self::Item>, effects: &Effects<Self::Item, Self::Error>) -> ControlFlow<Result<(), Self::Error>>;

    fn layout(&self, area: Rect, pane: Option<Pane>, footer_height: u16) -> [Rect; 3] {
        Layout::vertical([Constraint::Fill(2), pane.map_or(Constraint::Length(0), |_| Constraint::Fill(1)), Constraint::Length(footer_height.min(area.height / 2))]).areas(area)
    }

    fn view(&mut self, frame: &mut Frame<'_>, area: Rect, styles: &Styles);
}

#[derive(Clone, Copy, Debug)]
pub enum Mode {
    Mouse,
    Focus,
}

#[derive(Debug)]
pub enum Input<K, I> {
    Action(K),
    Event(Event),
    Item(I),
    Tick(Instant),
    End,
}

#[derive(derive_more::Debug)]
pub struct Effects<I, E>(UnboundedSender<LocalBoxStream<'static, Result<I, E>>>);

impl<I, E> Effects<I, E> {
    pub fn spawn(&self, effect: impl Stream<Item = Result<I, E>> + 'static) -> Result<(), ScreenError> {
        self.0.unbounded_send(effect.boxed_local()).map_err(|source| ScreenError::Ended { source: source.into_send_error() })
    }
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

#[derive(Debug, thiserror::Error)]
pub enum ScreenError {
    #[error("cannot {operation} the screen")]
    Terminal { operation: Operation, source: io::Error },
    #[error("cannot {} the screen, standard output is not a terminal", Operation::Draw)]
    Detached,
    #[error("cannot start an effect, the session has ended")]
    Ended { source: SendError },
    #[error("screen worker ended")]
    Worker(#[source] JoinError),
}

impl From<ScreenError> for sysexits::ExitCode {
    fn from(value: ScreenError) -> Self {
        match value {
            ScreenError::Terminal { source, .. } => source.into(),
            ScreenError::Detached => Self::Usage,
            ScreenError::Ended { .. } => Self::Software,
            ScreenError::Worker(_) => Self::TempFail,
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn ended(signal: Option<Signal>) -> ExitCode { signal.map_or(ExitCode::SUCCESS, Signal::report) }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn run<A, P, S>(
    Application { telemetry, layer, executor }: Application<impl FnOnce(&A) -> Builder, impl Layer>,
    start: impl AsyncFnOnce(Invocation<A>) -> Result<(P, S), NEVec<P::Error>> + Send + 'static,
) -> ExitCode
where
    A: CommandFactory + FromArgMatches + Send + 'static,
    P: Program,
    S: Stream<Item = Result<P::Item, P::Error>>,
{
    let held = Arc::new(Held::new(P::HISTORY, P::MODES));
    let subscriber = held.clone();
    let interact = move |invocation: Invocation<A>, mut signals: BoxStream<'static, Signal>| {
        let styles = match AutoStream::choice(&io::stdout()) {
            ColorChoice::Never => Styles::plain(),
            ColorChoice::Auto | ColorChoice::AlwaysAnsi | ColorChoice::Always => invocation.styles.clone(),
        };
        let (filter, level) = (invocation.filter.clone(), invocation.filter.level().as_log());
        tui_logger::set_default_level(tui_logger::LevelFilter::Trace);
        tui_logger::set_buffer_depth(P::HISTORY.get());
        io::stdout().is_terminal().ok_or_else(|| NEVec::new(P::Error::from(ScreenError::Detached)))?;
        match executor::block_on(select(pin!(start(invocation)), signals.next())) {
            Either::Right((signal, _)) => Ok(ended(signal)),
            Either::Left((started, _)) => started.and_then(|(program, items)| held.interact(program, items, signals, &filter, level, styles)),
        }
    };

    Application { telemetry, layer: TuiTracingSubscriberLayer.and_then(layer), executor }.dispatch(env::args_os(), subscriber, async move |invocation, signals| {
        rasm_processes::blocking(move || interact(invocation, signals)).await.map_err(|source| NEVec::new(P::Error::from(ScreenError::Worker(source))))?
    })
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use keymap::{Action, Binding, Pane};
