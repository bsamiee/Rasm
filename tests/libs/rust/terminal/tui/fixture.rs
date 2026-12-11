#![feature(default_field_values)]

use core::iter;
use core::num::NonZero;
use core::ops::ControlFlow;
use std::io;
use std::process::ExitCode;

use clap::Parser;
use clap::builder::Styles;
use crossterm::event::{Event, KeyCode, KeyModifiers};
use futures::stream;
use rasm_telemetry::process::{self, Filter};
use rasm_tui::{Action, Binding, Effects, Input, Mode, Operation, Program, ScreenError};
use ratatui::Frame;
use ratatui::layout::Rect;
use ratatui::widgets::Paragraph;
use tokio::runtime::Builder;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug)]
enum Item {
    Marked,
}

#[derive(Clone, Copy, Debug, derive_more::Display)]
#[display(rename_all = "kebab-case")]
enum Command {
    Mark,
    Fail,
    Stop,
    OverrideQuit,
    OverrideHelp,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Parser)]
#[command(name = "tui-fixture")]
struct Args {
    #[arg(long)]
    override_bindings: bool,
    #[arg(long, default_value_t = 0)]
    history_count: usize,
}

struct Fixture {
    filter: Filter,
    keys: Vec<Binding<Command>>,
    marker: &'static str,
    history_count: usize,
}

impl Program for Fixture {
    type Action = Command;
    type Item = Item;
    type Error = ScreenError;

    const HISTORY: NonZero<usize> = NonZero::new(256).unwrap();
    const MODES: &'static [Mode] = &[Mode::Mouse, Mode::Focus];

    fn keys(&self) -> &[Binding<Self::Action>] { &self.keys }

    fn update(&mut self, input: Input<Self::Action, Self::Item>, effects: &Effects<Self>) -> ControlFlow<Result<(), Self::Error>> {
        match input {
            Input::End => {
                for index in 0..self.history_count {
                    tracing::info!(history = index, "history");
                }
                tracing::info!("held-session-record");
                self.marker = "ready";
            }
            Input::Action(Command::Mark) =>
                if let Err(error) = effects.unbounded_send(Box::pin(stream::once(async { Ok(Item::Marked) }))) {
                    return ControlFlow::Break(Err(ScreenError::Terminal {
                        operation: Operation::Read,
                        source: io::Error::other(if error.is_full() { "fixture effect channel full" } else { "fixture effect receiver closed" }),
                    }));
                },
            Input::Item(Item::Marked) => {
                tracing::debug!("debug-session-record");
                self.marker = "marked";
            }
            #[expect(clippy::panic, reason = "Command::Fail deliberately panics to verify terminal restoration and telemetry flush on panic")]
            Input::Action(Command::Fail) => panic!("fixture deliberate panic"),
            Input::Action(Command::Stop) => return ControlFlow::Break(Ok(())),
            Input::Action(Command::OverrideQuit) => self.marker = "overrode-quit",
            Input::Action(Command::OverrideHelp) => self.marker = "overrode-help",
            Input::Event(Event::Key(key)) if key.modifiers.contains(KeyModifiers::SHIFT) =>
                self.marker = match key.code {
                    KeyCode::Up => "unbound-up",
                    KeyCode::Down => "unbound-down",
                    KeyCode::PageUp => "unbound-older",
                    KeyCode::PageDown => "unbound-newer",
                    KeyCode::End => "unbound-newest",
                    _ => "unbound-shift",
                },
            Input::Event(_) | Input::Tick(_) => {}
        }
        ControlFlow::Continue(())
    }

    fn view(&mut self, frame: &mut Frame<'_>, area: Rect, _styles: &Styles) {
        frame.render_widget(Paragraph::new(format!("fixture:{} | level:{} | body:{}", self.marker, self.filter.level(), area.height)), area);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() -> ExitCode {
    #[cfg(unix)]
    if let Err(source) = nix::unistd::setsid() {
        return sysexits::ExitCode::from(io::Error::from(source)).into();
    }
    rasm_tui::run(
        process::Program { scopes: vec![(module_path!(), None)], .. },
        tracing_subscriber::layer::Identity::new(),
        |_: &Args| Builder::new_current_thread(),
        async |invocation| {
            let row = |code, modifiers, action| Binding { code, modifiers, action: Action::Program(action) };
            let keys = vec![
                row(KeyCode::Char('m'), KeyModifiers::NONE, Command::Mark),
                row(KeyCode::Char('p'), KeyModifiers::NONE, Command::Fail),
                row(KeyCode::Char('q'), KeyModifiers::NONE, Command::Stop),
            ];
            let overrides = invocation
                .args
                .override_bindings
                .then(|| [row(KeyCode::Char('c'), KeyModifiers::CONTROL, Command::OverrideQuit), row(KeyCode::F(1), KeyModifiers::NONE, Command::OverrideHelp)])
                .into_iter()
                .flatten();

            Ok((Fixture { filter: invocation.filter, keys: iter::chain(keys, overrides).collect(), marker: "starting", history_count: invocation.args.history_count }, stream::empty()))
        },
    )
}
