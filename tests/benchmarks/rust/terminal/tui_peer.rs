#![feature(default_field_values)]

use core::ops::ControlFlow;
use std::io::{self, Write as _};
use std::process::ExitCode;

use clap::Parser;
use clap::builder::Styles;
use crossterm::event::{Event, KeyCode, KeyModifiers};
use futures::channel::mpsc::UnboundedSender;
use futures::stream::{self, LocalBoxStream};
use rasm_tui::{Action, Binding, Input, Program, ScreenError};
use ratatui::Frame;
use ratatui::layout::Rect;
use ratatui::widgets::Paragraph;
use tokio::runtime::Builder;
use tracing_subscriber::layer::Identity;
use xxhash_rust::xxh3::Xxh3Default;

// --- [CONSTANTS] -----------------------------------------------------------------------

const READY: &str = "keys-ready";
const REPORT: u16 = u16::MAX;
const UNBOUND: u16 = u16::MAX - 1;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Parser)]
struct Arguments {
    #[arg(long)]
    keys: String,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Refusal {
    #[error(transparent)]
    Screen(#[from] ScreenError),
    #[error("cannot report the dispatched actions")]
    Report(#[source] io::Error),
}

impl From<Refusal> for sysexits::ExitCode {
    fn from(value: Refusal) -> Self {
        match value {
            Refusal::Screen(screen) => screen.into(),
            Refusal::Report(source) => source.into(),
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct Session {
    keys: Vec<Binding<u16>>,
    dispatched: Xxh3Default,
}

impl Session {
    fn new(glyphs: &str) -> Self {
        let bound = glyphs.chars().zip(0_u16..).map(|(glyph, action)| Binding { code: KeyCode::Char(glyph), modifiers: KeyModifiers::NONE, action: Action::Program(action) });
        Self { keys: bound.chain([Binding { code: KeyCode::Enter, modifiers: KeyModifiers::NONE, action: Action::Program(REPORT) }]).collect(), dispatched: Xxh3Default::new() }
    }
}

impl Program for Session {
    type Action = u16;
    type Item = ();
    type Error = Refusal;

    fn keys(&self) -> &[Binding<Self::Action>] { &self.keys }

    fn update(&mut self, input: Input<Self::Action, Self::Item>, _effects: &UnboundedSender<LocalBoxStream<'static, Result<Self::Item, Self::Error>>>) -> ControlFlow<Result<(), Self::Error>> {
        match input {
            Input::Action(REPORT) => {
                let reported = writeln!(io::stderr(), "{:016x}", self.dispatched.digest());
                self.dispatched.reset();
                reported.map_or_else(|source| ControlFlow::Break(Err(Refusal::Report(source))), ControlFlow::Continue)
            }
            Input::Action(action) => {
                self.dispatched.update(&action.to_le_bytes());
                ControlFlow::Continue(())
            }
            Input::Event(Event::Key(key)) if key.is_press() => {
                self.dispatched.update(&UNBOUND.to_le_bytes());
                ControlFlow::Continue(())
            }
            Input::Event(_) | Input::Item(()) | Input::Tick(_) | Input::End => ControlFlow::Continue(()),
        }
    }

    fn view(&mut self, frame: &mut Frame<'_>, area: Rect, _styles: &Styles) { frame.render_widget(Paragraph::new(READY), area); }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn session() -> ExitCode {
    rasm_tui::run(
        rasm_telemetry::process::Program { scopes: vec![(env!("CARGO_CRATE_NAME"), None)], .. },
        Identity::new(),
        |_: &Arguments| Builder::new_current_thread(),
        async |invocation| Ok((Session::new(&invocation.args.keys), stream::empty())),
    )
}

fn main() -> ExitCode {
    cfg_select! {
        unix => { nix::unistd::setsid().map_or_else(|source| sysexits::ExitCode::from(io::Error::from(source)).into(), |_| session()) }
        _ => { session() }
    }
}
