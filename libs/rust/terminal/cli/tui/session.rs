use core::num::NonZero;
use core::ops::ControlFlow;
use core::pin::pin;
use core::{future, iter, mem};
use std::collections::VecDeque;
use std::error::Report;
use std::io::{self, Write};
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::nonpoison::Mutex;
use std::{panic, thread};

use clap::builder::Styles;
use crossterm::cursor::Show;
use crossterm::event::{DisableBracketedPaste, DisableFocusChange, DisableMouseCapture, EnableBracketedPaste, EnableFocusChange, EnableMouseCapture, Event, EventStream};
#[cfg(unix)]
use crossterm::event::{KeyboardEnhancementFlags, PopKeyboardEnhancementFlags, PushKeyboardEnhancementFlags};
use crossterm::queue;
use crossterm::terminal::{self, EnterAlternateScreen, LeaveAlternateScreen};
use futures::future::Either;
use futures::{FutureExt as _, Stream, StreamExt as _, executor, stream};
use futures_channel::mpsc;
use futures_core::stream::BoxStream;
use itertools::Itertools as _;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_telemetry::process::Filter;
use ratatui::backend::CrosstermBackend;
use ratatui::layout::{Constraint, Layout};
use ratatui::text::{Line, Span, Text};
use ratatui::widgets::{Block, Cell, Row, Table};
use ratatui::{DefaultTerminal, Terminal};
use ratatui_core::style::Style;
#[cfg(unix)]
use rustix::process::{Signal, kill_current_process_group};
use tokio::time::{self, MissedTickBehavior};
use tokio_stream::wrappers::IntervalStream;
use tracing_log::AsTrace as _;
use tui_logger::{LevelFilter, TuiLoggerWidget, TuiWidgetEvent, TuiWidgetState};
use validated::Validated;

use super::keymap::{self, Action, Pane};
use super::{Effects, Input, Mode, Operation, Program, ScreenError};
use crate::command;

// --- [TYPES] ---------------------------------------------------------------------------

struct Active {
    lines: VecDeque<Vec<u8>>,
    restore: Vec<fn(&mut io::StdoutLock<'static>) -> io::Result<()>>,
}

pub(super) struct Held {
    active: Mutex<Option<Active>>,
    depth: NonZero<usize>,
    modes: &'static [Mode],
}

impl Held {
    pub(super) fn new(depth: NonZero<usize>, modes: &'static [Mode]) -> Self { Self { active: Mutex::default(), depth, modes } }

    pub(super) fn interact<P>(
        self: &Arc<Self>,
        program: P,
        items: impl Stream<Item = Result<P::Item, P::Error>>,
        signals: BoxStream<'static, command::Signal>,
        filter: &Filter,
        level: LevelFilter,
        styles: Styles,
    ) -> Result<ExitCode, NEVec<P::Error>>
    where
        P: Program,
    {
        const BATCH: usize = 256;
        let mut ticks = time::interval(P::REFRESH);
        ticks.set_missed_tick_behavior(MissedTickBehavior::Skip);
        let stop = signals.into_future().map(|(signal, _)| signal).boxed().shared();
        let (mut screen, entering) = self.open(filter, level);
        let outcome = entering.map_err(|source| NEVec::new(P::Error::from(failed(Operation::Enter)(source)))).and_then(|terminal| {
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
                .take_until(stop.clone())
                .ready_chunks(BATCH)
            );
            Session {
                terminal,
                program,
                pane: None,
                level,
                logs: TuiWidgetState::new().set_default_display_level(level),
                filter,
                styles,
                effects: Effects(effects),
                #[cfg(unix)]
                held: self,
                failures: Vec::new(),
            }
            .run(inputs.as_mut())
            .map(|()| super::ended(stop.peek().copied().flatten()))
        });

        let released = screen.close().map_err(|sources| sources.into_nonempty_iter().map(P::Error::from).collect());
        outcome.map_or_else(Validated::Fail, Validated::Good).map2(released.map_or_else(Validated::Fail, Validated::Good), |status, ()| status).ok()
    }

    fn open<'held>(self: &'held Arc<Self>, filter: &'held Filter, level: LevelFilter) -> (Screen<'held>, io::Result<DefaultTerminal>) {
        let (owner, held) = (thread::current_id(), Arc::downgrade(self));
        panic::update_hook(move |hook, info| {
            let screen = (cfg!(panic = "abort") || thread::current_id() == owner).then(|| held.upgrade()).flatten();
            reported(screen.iter().flat_map(|screen| screen.release().err().into_iter().flatten().map(failed(Operation::Leave))));
            hook(info);
        });
        let screen = Screen { held: Some(self.as_ref()), filter, level };
        let terminal = self.enter().and_then(|()| Terminal::new(CrosstermBackend::new(io::stdout())));
        (screen, terminal)
    }

    fn enter(&self) -> io::Result<()> {
        let mut out = io::stdout().lock();
        let _stderr = io::stderr().lock();
        let raw: fn(&mut io::StdoutLock<'static>) -> io::Result<()> = |_| terminal::disable_raw_mode();
        let restore = (!terminal::is_raw_mode_enabled()?).then(|| terminal::enable_raw_mode().map(|()| raw)).transpose()?;
        self.active.set(Some(Active { lines: VecDeque::new(), restore: restore.into_iter().collect() }));
        let entered = |result: io::Result<()>, undo| {
            self.active.with_mut(|active| active.iter_mut().for_each(|active| active.restore.push(undo)));
            result
        };
        entered(queue!(out, EnterAlternateScreen), |out| queue!(out, LeaveAlternateScreen))?;
        entered(queue!(out, EnableBracketedPaste), |out| queue!(out, DisableBracketedPaste))?;
        #[cfg(unix)]
        entered(queue!(out, PushKeyboardEnhancementFlags(KeyboardEnhancementFlags::DISAMBIGUATE_ESCAPE_CODES | KeyboardEnhancementFlags::REPORT_ALTERNATE_KEYS)), |out| {
            queue!(out, PopKeyboardEnhancementFlags)
        })?;
        self.modes.iter().try_for_each(|mode| match mode {
            Mode::Mouse => entered(queue!(out, EnableMouseCapture), |out| queue!(out, DisableMouseCapture)),
            Mode::Focus => entered(queue!(out, EnableFocusChange), |out| queue!(out, DisableFocusChange)),
        })?;
        out.flush()
    }

    fn release(&self) -> Result<(), NEVec<io::Error>> {
        let mut out = io::stdout().lock();
        let mut stderr = io::stderr().lock();
        self.active.replace(None).map_or(Ok(()), |Active { lines, restore }| {
            let cursor = queue!(out, Show);
            let released = restore.into_iter().rev().map(|undo| Validated::from(undo(&mut out))).collect::<Validated<(), _>>();
            iter::chain([Validated::from(cursor), released], [out.flush(), lines.iter().try_for_each(|line| stderr.write_all(line))].map(Validated::from)).collect::<Validated<(), _>>().ok()
        })
    }
}

impl Write for &Held {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let mut stderr = io::stderr().lock();
        self.active.with_mut(|active| match (buf, active) {
            ([], _) => Ok(0),
            (_, None) => stderr.write(buf),
            (_, Some(Active { lines, .. })) => {
                let mut line = (lines.len() == self.depth.get()).then(|| lines.pop_front()).flatten().unwrap_or_default();
                line.clear();
                line.extend_from_slice(buf);
                lines.push_back(line);
                Ok(buf.len())
            }
        })
    }

    fn flush(&mut self) -> io::Result<()> { Ok(()) }
}

struct Screen<'held> {
    held: Option<&'held Held>,
    filter: &'held Filter,
    level: LevelFilter,
}

impl Screen<'_> {
    fn close(&mut self) -> Result<(), NEVec<ScreenError>> {
        self.held.take().map_or(Ok(()), |held| {
            reloaded(self.filter, self.level);
            held.release().map_err(|sources| sources.into_nonempty_iter().map(failed(Operation::Leave)).collect())
        })
    }
}

impl Drop for Screen<'_> {
    fn drop(&mut self) { reported(self.close().err().into_iter().flatten()); }
}

struct Session<'screen, P>
where P: Program
{
    terminal: DefaultTerminal,
    program: P,
    pane: Option<Pane>,

    level: LevelFilter,
    logs: TuiWidgetState,
    filter: &'screen Filter,
    styles: Styles,

    effects: Effects<P::Item, P::Error>,
    #[cfg(unix)]
    held: &'screen Held,
    failures: Vec<P::Error>,
}

impl<P: Program> Session<'_, P> {
    fn run<B>(mut self, batches: impl Stream<Item = B> + Unpin) -> Result<(), NEVec<P::Error>>
    where B: IntoIterator<Item = Result<Input<P::Action, P::Item>, Either<io::Error, P::Error>>> {
        _ = executor::block_on_stream(batches).try_for_each(|batch| self.batch(batch));
        NEVec::try_from_vec(self.failures).map_or(Ok(()), Err)
    }

    fn batch(&mut self, inputs: impl IntoIterator<Item = Result<Input<P::Action, P::Item>, Either<io::Error, P::Error>>>) -> ControlFlow<()> {
        inputs.into_iter().try_for_each(|input| match input {
            Ok(Input::Event(event)) => self.keyed(event),
            Ok(input @ (Input::Action(_) | Input::Item(_) | Input::Tick(_) | Input::End)) => self.updated(input),
            Err(Either::Left(source)) => self.ended(Operation::Read, [source]),
            Err(Either::Right(failure)) => {
                self.failures.push(failure);
                ControlFlow::Continue(())
            }
        })?;

        tui_logger::move_events();
        let shown = self
            .terminal
            .draw(|frame| {
                let styles = &self.styles;
                let rows = keymap::resolved(self.program.keys(), self.pane)
                    .unique_by(|(chord, _, active)| (*chord, *active))
                    .map(|(_, row, active)| (row.chord().to_string(), row.action.to_string(), active))
                    .collect::<Vec<_>>();
                let toned = |active: bool, &style: &anstyle::Style| {
                    if active { style } else { *styles.get_placeholder() }
                };
                let bordered = |shown: Pane| Block::bordered().title(Line::styled(shown.to_string(), *styles.get_header()));

                let gap = Span::raw("  ");
                let width = usize::from(frame.area().width);
                let footer = rows
                    .iter()
                    .filter(|&(_, _, active)| *active)
                    .map(|(key, action, _)| Line::from_iter([Span::styled(key, *styles.get_literal()), Span::raw(" "), Span::styled(action, *styles.get_context())]))
                    .map(|line| (line.width(), line))
                    .coalesce(|(occupied, mut line), (next, hint)| match occupied.saturating_add(gap.width()).saturating_add(next) {
                        joined if joined <= width => {
                            line.spans.push(gap.clone());
                            line.spans.extend(hint);
                            Ok((joined, line))
                        }
                        _ => Err(((occupied, line), (next, hint))),
                    })
                    .map(|(_, line)| line)
                    .collect::<Text<'_>>();
                let [body, lower, bottom] = Layout::vertical([
                    Constraint::Fill(2),
                    self.pane.map_or(Constraint::Length(0), |_shown| Constraint::Fill(1)),
                    Constraint::Length(footer.height().saturating_cast::<u16>().min(frame.area().height / 2)),
                ])
                .areas(frame.area());

                self.program.view(frame, body, styles);
                match self.pane {
                    Some(shown @ Pane::Logs) => frame.render_widget(
                        TuiLoggerWidget::default()
                            .block(bordered(shown))
                            .style_error(Style::from(*styles.get_error()))
                            .style_warn(Style::from(*styles.get_invalid()))
                            .style_info(Style::from(*styles.get_valid()))
                            .style_debug(Style::from(*styles.get_context()))
                            .style_trace(Style::from(*styles.get_placeholder()))
                            .state(&self.logs),
                        lower,
                    ),
                    Some(shown @ Pane::Keys) => frame.render_widget(
                        Table::new(
                            rows.iter().map(|(key, action, active)| {
                                Row::new([Cell::from(key.as_str()).style(toned(*active, styles.get_literal())), Cell::from(action.as_str()).style(toned(*active, styles.get_context()))])
                            }),
                            [Constraint::Fill(1), Constraint::Fill(3)],
                        )
                        .block(bordered(shown)),
                        lower,
                    ),
                    None => {}
                }
                frame.render_widget(footer, bottom);
            })
            .map(|_| ());
        shown.map_or_else(|source| self.ended(Operation::Draw, [source]), |()| ControlFlow::Continue(()))
    }

    fn keyed(&mut self, event: Event) -> ControlFlow<()> {
        let paged = |navigation| {
            self.logs.transition(navigation);
            ControlFlow::Continue(())
        };
        let bound = event
            .as_key_event()
            .filter(|key| !key.is_release())
            .map(keymap::normalized)
            .and_then(|pressed| keymap::resolved(self.program.keys(), self.pane).find_map(|(chord, row, active)| (active && chord == pressed).then(|| row.into_owned().action)));
        match bound {
            Some(Action::Quit) => ControlFlow::Break(()),
            #[cfg(unix)]
            Some(Action::Suspend) => {
                let resumed = self
                    .held
                    .release()
                    .and_then(|()| kill_current_process_group(Signal::TSTP).map_err(io::Error::from).and_then(|()| self.held.enter()).and_then(|()| self.terminal.clear()).map_err(NEVec::new));
                resumed.map_or_else(|sources| self.ended(Operation::Suspend, sources), |()| ControlFlow::Continue(()))
            }
            Some(Action::Toggle(pane)) => {
                self.pane = (self.pane != Some(pane)).then_some(pane);
                ControlFlow::Continue(())
            }
            Some(Action::Older) => paged(TuiWidgetEvent::PrevPageKey),
            Some(Action::Newer) => paged(TuiWidgetEvent::NextPageKey),
            Some(Action::Newest) => paged(TuiWidgetEvent::EscapeKey),
            Some(Action::Verbose) => self.leveled(self.level.increment_severity()),
            Some(Action::Quiet) => self.leveled(self.level.decrement_severity()),
            Some(Action::Program(action)) => self.updated(Input::Action(action)),
            None => self.updated(Input::Event(event)),
        }
    }

    fn updated(&mut self, input: Input<P::Action, P::Item>) -> ControlFlow<()> { self.program.update(input, &self.effects).map_break(|outcome| self.failures.extend(outcome.err())) }

    fn leveled(&mut self, level: LevelFilter) -> ControlFlow<()> {
        self.level = level;
        reloaded(self.filter, level);
        self.logs = mem::take(&mut self.logs).set_default_display_level(level);
        ControlFlow::Continue(())
    }

    fn ended(&mut self, operation: Operation, sources: impl IntoIterator<Item = io::Error>) -> ControlFlow<()> {
        self.failures.extend(sources.into_iter().map(failed(operation)).map(P::Error::from));
        ControlFlow::Break(())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn failed(operation: Operation) -> impl Fn(io::Error) -> ScreenError { move |source| ScreenError::Terminal { operation, source } }

fn reported(errors: impl IntoIterator<Item = ScreenError>) { errors.into_iter().for_each(|error| tracing::error!({ EXCEPTION_MESSAGE } = %Report::new(&error), "terminal release failed")); }

fn reloaded(filter: &Filter, level: LevelFilter) {
    filter.reload(level.as_trace()).unwrap_or_else(|error| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(&error), "tracing filter reload failed"));
}
