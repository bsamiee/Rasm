#![feature(default_field_values)]

#[cfg(unix)]
use core::ops::ControlFlow;
#[cfg(unix)]
use core::sync::atomic::{AtomicU64, Ordering};
use std::process::ExitCode;
#[cfg(unix)]
use std::{
    io::{self, Write as _},
    sync::Arc,
};

#[cfg(unix)]
use clap::{Parser, builder::Styles};
#[cfg(unix)]
use crossterm::event::{Event, KeyCode, KeyModifiers};
#[cfg(unix)]
use futures::{channel::mpsc::UnboundedSender, stream::{self, LocalBoxStream}};
#[cfg(unix)]
use rasm_bench::must;
#[cfg(unix)]
use rasm_tui::{Action, Binding, Input, Program, ScreenError};
#[cfg(unix)]
use ratatui::{Frame, layout::Rect, widgets::Paragraph};
#[cfg(unix)]
use tokio::runtime::Builder;
use xxhash_rust::xxh3::Xxh3Default;

// --- [MODELS] --------------------------------------------------------------------------

#[cfg(unix)]
#[derive(Parser)]
struct Arguments;

#[cfg(unix)]
struct Session {
    keys: Vec<Binding<u8>>,
    dispatched: Xxh3Default,
    result: Arc<AtomicU64>,
}

#[cfg(unix)]
impl Program for Session {
    type Action = u8;
    type Item = ();
    type Error = ScreenError;

    fn keys(&self) -> &[Binding<Self::Action>] { &self.keys }

    fn update(&mut self, input: Input<Self::Action, Self::Item>, _effects: &UnboundedSender<LocalBoxStream<'static, Result<Self::Item, Self::Error>>>) -> ControlFlow<Result<(), Self::Error>> {
        match input {
            Input::Action(0) => {
                self.result.store(self.dispatched.digest(), Ordering::Relaxed);
                ControlFlow::Break(Ok(()))
            }
            Input::Action(action) => {
                self.dispatched.update(&[action]);
                ControlFlow::Continue(())
            }
            Input::Event(Event::Key(_)) => {
                self.dispatched.update(&[255]);
                ControlFlow::Continue(())
            }
            Input::Event(_) | Input::Item(()) | Input::Tick(_) | Input::End => ControlFlow::Continue(()),
        }
    }

    fn view(&mut self, frame: &mut Frame<'_>, area: Rect, _styles: &Styles) { frame.render_widget(Paragraph::new("dispatch-ready"), area); }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[cfg(unix)]
fn main() -> ExitCode {
    if let Err(source) = nix::unistd::setsid() {
        return sysexits::ExitCode::from(io::Error::from(source)).into();
    }
    let result = Arc::new(AtomicU64::new(0));
    let published = Arc::clone(&result);
    let status = rasm_tui::run(
        rasm_telemetry::process::Program { scopes: vec![(env!("CARGO_CRATE_NAME"), None)], .. },
        tracing_subscriber::layer::Identity::new(),
        |_: &Arguments| Builder::new_current_thread(),
        async move |_| {
            let modifiers = [
                KeyModifiers::NONE,
                KeyModifiers::CONTROL,
                KeyModifiers::ALT,
                KeyModifiers::SHIFT,
                KeyModifiers::CONTROL | KeyModifiers::ALT,
                KeyModifiers::CONTROL | KeyModifiers::SHIFT,
                KeyModifiers::SHIFT | KeyModifiers::ALT,
            ];
            let keys = (0_u8..64)
                .map(|index| {
                    let (code, modifiers, action) = match index {
                        0 => (KeyCode::Char('a'), KeyModifiers::NONE, 1),
                        9 => (KeyCode::Char('b'), KeyModifiers::NONE, 2),
                        18 => (KeyCode::Char('a'), KeyModifiers::SHIFT, 3),
                        27 => (KeyCode::Char('é'), KeyModifiers::NONE, 4),
                        36 => (KeyCode::Char('梁'), KeyModifiers::NONE, 5),
                        45 => (KeyCode::Char('م'), KeyModifiers::NONE, 6),
                        54 => (KeyCode::BackTab, KeyModifiers::SHIFT, 7),
                        63 => (KeyCode::Char('q'), KeyModifiers::NONE, 0),
                        _ => (KeyCode::F(3 + index % 10), modifiers[usize::from(index / 10)], 10 + index),
                    };
                    Binding { code, modifiers, action: Action::Program(action) }
                })
                .collect();
            Ok((Session { keys, dispatched: Xxh3Default::new(), result: published }, stream::empty()))
        },
    );
    must(writeln!(io::stdout(), "dispatch-result={:016x}", result.load(Ordering::Relaxed)));
    status
}

#[cfg(not(unix))]
fn main() -> ExitCode { ExitCode::FAILURE }
