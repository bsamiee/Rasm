use core::iter;
use core::num::NonZero;
use core::ops::ControlFlow;
use std::collections::VecDeque;
use std::error::Report;
use std::io::{self, Write};
#[cfg(unix)]
use std::sync::Arc;
use std::sync::nonpoison::Mutex;

use clap::builder::Styles;
use crossterm::cursor::Show;
use crossterm::event::{
    DisableBracketedPaste, DisableFocusChange, DisableMouseCapture, EnableBracketedPaste,
    EnableFocusChange, EnableMouseCapture, Event, KeyEvent,
};
#[cfg(unix)]
use crossterm::event::{
    KeyboardEnhancementFlags, PopKeyboardEnhancementFlags, PushKeyboardEnhancementFlags,
};
use crossterm::queue;
use crossterm::terminal::{self, EnterAlternateScreen, LeaveAlternateScreen};
use futures::future::Either;
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rasm_telemetry::process::Filter;
use ratatui::DefaultTerminal;
use ratatui::layout::{Constraint, Layout};
use ratatui::text::{Line, Span, Text};
use ratatui::widgets::{Block, Cell, Row, Table};
use ratatui_core::style::Style;
#[cfg(unix)]
use rustix::process::{Signal, kill_current_process_group};
use tracing_log::AsTrace as _;
use tui_logger::{LevelFilter, TuiLoggerWidget, TuiWidgetEvent, TuiWidgetState};
use validated::Validated;

use crate::keymap::{self, Action, Pane};
use crate::{Effects, Input, Mode, Operation, Program, ScreenError};

// --- [SERVICES] ------------------------------------------------------------------------

pub(crate) struct Held {
    pub(crate) lines: Mutex<Option<VecDeque<Box<[u8]>>>>,
    pub(crate) depth: NonZero<usize>,
}

impl Write for &Held {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.written(buf.len(), Write::write, buf)
    }

    fn write_all(&mut self, buf: &[u8]) -> io::Result<()> {
        match buf {
            [] => Ok(()),
            [_, ..] => self.written((), Write::write_all, buf),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl Held {
    fn written<T>(
        &self,
        buffered: T,
        write: impl FnOnce(&mut io::StderrLock<'static>, &[u8]) -> io::Result<T>,
        buf: &[u8],
    ) -> io::Result<T> {
        let mut stderr = io::stderr().lock();
        self.lines.with_mut(|lines| match lines {
            None => write(&mut stderr, buf),
            Some(lines) => {
                lines.retain_back(self.depth.get() - 1);
                lines.push_back(Box::from(buf));
                Ok(buffered)
            }
        })
    }
}

pub(crate) struct Session<P>
where
    P: Program,
{
    pub(crate) terminal: DefaultTerminal,
    pub(crate) program: P,
    pub(crate) pane: Option<Pane>,
    pub(crate) level: LevelFilter,
    pub(crate) logs: TuiWidgetState,
    pub(crate) filter: Filter,
    pub(crate) effects: Effects<P::Item, P::Error>,
    #[cfg(unix)]
    pub(crate) held: Arc<Held>,
    pub(crate) failures: Vec<P::Error>,
}

impl<P> Session<P>
where
    P: Program,
{
    fn failing(mut self, failures: impl IntoIterator<Item = P::Error>) -> Self {
        self.failures.extend(failures);
        self
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn entered(modes: &[Mode], held: &Held) -> io::Result<()> {
    let mut out = io::stdout().lock();
    let _stderr = io::stderr().lock();
    terminal::enable_raw_mode()?;
    held.lines.set(Some(VecDeque::new()));
    queue!(out, EnterAlternateScreen, EnableBracketedPaste)?;
    #[cfg(unix)]
    queue!(
        out,
        PushKeyboardEnhancementFlags(
            KeyboardEnhancementFlags::DISAMBIGUATE_ESCAPE_CODES
                | KeyboardEnhancementFlags::REPORT_ALTERNATE_KEYS
        )
    )?;
    modes.iter().try_for_each(|mode| match mode {
        Mode::Mouse => queue!(out, EnableMouseCapture),
        Mode::Focus => queue!(out, EnableFocusChange),
    })?;
    out.flush()
}

fn released(modes: &[Mode], held: &Held) -> Result<(), NEVec<io::Error>> {
    let mut out = io::stdout().lock();
    let mut stderr = io::stderr().lock();
    match held.lines.replace(None) {
        None => Ok(()),
        Some(backlog) => {
            #[cfg(unix)]
            let popped = queue!(out, PopKeyboardEnhancementFlags);
            let disabled = modes
                .iter()
                .map(|mode| match mode {
                    Mode::Mouse => queue!(out, DisableMouseCapture),
                    Mode::Focus => queue!(out, DisableFocusChange),
                })
                .collect::<Validated<(), _>>();
            let restored = [
                queue!(out, DisableBracketedPaste),
                queue!(out, Show),
                queue!(out, LeaveAlternateScreen),
                out.flush(),
            ];
            let cooked = terminal::disable_raw_mode();
            let delivered = backlog.iter().try_for_each(|line| stderr.write_all(line));
            iter::chain(
                [
                    Validated::from(cooked),
                    #[cfg(unix)]
                    Validated::from(popped),
                    disabled,
                ],
                restored.map(Validated::from),
            )
            .chain([Validated::from(delivered)])
            .collect::<Validated<(), _>>()
            .ok()
        }
    }
}

pub(crate) fn failed(operation: Operation) -> impl Fn(io::Error) -> ScreenError {
    move |source| ScreenError::Terminal { operation, source }
}

pub(crate) fn left(modes: &[Mode], held: &Held) -> impl Iterator<Item = ScreenError> {
    released(modes, held)
        .err()
        .into_iter()
        .flatten()
        .map(failed(Operation::Leave))
}

pub(crate) fn reloaded(filter: &Filter, level: LevelFilter) {
    filter.reload(level.as_trace()).unwrap_or_else(|error| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(&error), "tracing filter reload failed"));
}

pub(crate) fn batched<P>(
    initial: Session<P>,
    inputs: impl IntoIterator<Item = Result<Input<P::Action, P::Item>, Either<io::Error, P::Error>>>,
    styles: &Styles,
) -> ControlFlow<Session<P>, Session<P>>
where
    P: Program,
{
    let ended = |session: Session<P>,
                 operation: Operation,
                 outcome: Result<(), NEVec<io::Error>>| match outcome {
        Ok(()) => ControlFlow::Continue(session),
        Err(sources) => ControlFlow::Break(
            session.failing(
                sources
                    .into_iter()
                    .map(failed(operation))
                    .map(P::Error::from),
            ),
        ),
    };
    let updated = |mut session: Session<P>, input: Input<P::Action, P::Item>| match session
        .program
        .update(input, &session.effects)
    {
        ControlFlow::Continue(()) => ControlFlow::Continue(session),
        ControlFlow::Break(outcome) => ControlFlow::Break(session.failing(outcome.err())),
    };
    #[cfg(unix)]
    let suspended = |mut current: Session<P>| {
        let resumed = released(P::MODES, &current.held).and_then(|()| {
            (try bikeshed io::Result<()> {
                kill_current_process_group(Signal::TSTP)?;
                entered(P::MODES, &current.held)?;
                current.terminal.clear()?
            })
            .map_err(NEVec::new)
        });
        ended(current, Operation::Suspend, resumed)
    };
    let keyed = |session: Session<P>, event: Event| {
        let leveled = |current: Session<P>, step: fn(&LevelFilter) -> LevelFilter| {
            let level = step(&current.level);
            reloaded(&current.filter, level);
            ControlFlow::Continue(Session {
                level,
                logs: current.logs.set_default_display_level(level),
                ..current
            })
        };
        let paged = |current: Session<P>, page: TuiWidgetEvent| {
            current.logs.transition(page);
            ControlFlow::Continue(current)
        };
        let bound = event
            .as_key_event()
            .filter(|key| !key.is_release())
            .map(keymap::normalized)
            .and_then(|pressed| {
                keymap::resolved(session.program.keys())
                    .find(|row| {
                        keymap::active(&row.action, session.pane)
                            && KeyEvent::from(&**row) == pressed
                    })
                    .map(|row| row.into_owned().action)
            });
        match bound {
            Some(Action::Quit) => ControlFlow::Break(session),
            #[cfg(unix)]
            Some(Action::Suspend) => suspended(session),
            Some(Action::Toggle(pane)) => ControlFlow::Continue(Session {
                pane: (session.pane != Some(pane)).then_some(pane),
                ..session
            }),
            Some(Action::Older) => paged(session, TuiWidgetEvent::PrevPageKey),
            Some(Action::Newer) => paged(session, TuiWidgetEvent::NextPageKey),
            Some(Action::Newest) => paged(session, TuiWidgetEvent::EscapeKey),
            Some(Action::Verbose) => leveled(session, LevelFilter::increment_severity),
            Some(Action::Quiet) => leveled(session, LevelFilter::decrement_severity),
            Some(Action::Program(action)) => updated(session, Input::Action(action)),
            None => updated(session, Input::Event(event)),
        }
    };
    let mut folded = inputs
        .into_iter()
        .try_fold(initial, |session, input| match input {
            Ok(Input::Event(event)) => keyed(session, event),
            Ok(input @ (Input::Action(_) | Input::Item(_) | Input::Tick(_) | Input::End)) => {
                updated(session, input)
            }
            Err(Either::Left(source)) => ended(session, Operation::Read, Err(NEVec::new(source))),
            Err(Either::Right(failure)) => ControlFlow::Continue(session.failing([failure])),
        })?;
    tui_logger::move_events();
    let shown = folded
        .terminal
        .draw(|frame| {
            let rows = keymap::resolved(folded.program.keys())
                .map(|row| (keymap::active(&row.action, folded.pane), row))
                .filter(|(active, _)| *active || folded.pane == Some(Pane::Keys))
                .unique_by(|(active, row)| (KeyEvent::from(&**row), *active))
                .map(|(active, row)| {
                    (
                        if row.modifiers.is_empty() {
                            row.code.to_string()
                        } else {
                            format!("{}+{}", row.modifiers, row.code)
                        },
                        row.action.to_string(),
                        active,
                    )
                })
                .collect::<Vec<_>>();
            let toned = |active: bool, style: &anstyle::Style| {
                if active {
                    *style
                } else {
                    *styles.get_placeholder()
                }
            };
            let bordered = |shown: Pane| {
                Block::bordered().title(Line::styled(shown.to_string(), *styles.get_header()))
            };
            let gap = Span::raw("  ");
            let width = usize::from(frame.area().width);
            let footer = rows
                .iter()
                .filter(|(_, _, active)| *active)
                .map(|(key, action, _)| {
                    Line::from_iter([
                        Span::styled(key.as_str(), *styles.get_literal()),
                        Span::raw(" "),
                        Span::styled(action.as_str(), *styles.get_context()),
                    ])
                })
                .map(|line| (line.width(), line))
                .coalesce(|(occupied, line), (next, hint)| {
                    match occupied.saturating_add(gap.width()).saturating_add(next) {
                        joined if joined <= width => Ok((
                            joined,
                            Line {
                                spans: iter::chain(line.spans, iter::once(gap.clone()))
                                    .chain(hint)
                                    .collect(),
                                ..line
                            },
                        )),
                        _ => Err(((occupied, line), (next, hint))),
                    }
                })
                .map(|(_, line)| line)
                .collect::<Text<'_>>();
            let [body, lower, bottom] = Layout::vertical([
                Constraint::Fill(2),
                folded
                    .pane
                    .map_or(Constraint::Length(0), |_shown| Constraint::Fill(1)),
                Constraint::Length(footer.height().saturating_cast()),
            ])
            .areas(frame.area());
            folded.program.view(frame, body, styles);
            match folded.pane {
                Some(shown @ Pane::Logs) => frame.render_widget(
                    TuiLoggerWidget::default()
                        .block(bordered(shown))
                        .style_error(Style::from(*styles.get_error()))
                        .style_warn(Style::from(*styles.get_invalid()))
                        .style_info(Style::from(*styles.get_valid()))
                        .style_debug(Style::from(*styles.get_context()))
                        .style_trace(Style::from(*styles.get_placeholder()))
                        .state(&folded.logs),
                    lower,
                ),
                Some(shown @ Pane::Keys) => frame.render_widget(
                    Table::new(
                        rows.iter().map(|(key, action, active)| {
                            Row::new([
                                Cell::from(key.as_str())
                                    .style(toned(*active, styles.get_literal())),
                                Cell::from(action.as_str())
                                    .style(toned(*active, styles.get_context())),
                            ])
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
        .map(|_frame| ())
        .map_err(NEVec::new);
    ended(folded, Operation::Draw, shown)
}
