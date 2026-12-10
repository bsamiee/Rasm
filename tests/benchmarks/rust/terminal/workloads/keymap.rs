use core::hint::black_box;

use crossterm::event::{KeyCode, KeyEvent, KeyEventKind, KeyModifiers};
use rasm_bench::Xxh3Default;
use rasm_tui::{Action, Binding};

use crate::corpus::Corpus;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct BindingBatch {
    bindings: Vec<Binding<u16>>,
    events: Vec<KeyEvent>,
}

impl BindingBatch {
    pub(crate) fn prepared(corpus: Corpus, count: usize) -> (Self, u64) {
        let input = |code, modifiers, action| Binding { code, modifiers, action: Action::Program(action) };
        let plain = KeyModifiers::NONE;
        let shift = KeyModifiers::SHIFT;
        let control = KeyModifiers::CONTROL;
        let shifted_control = shift | control;
        let rows = [
            (input(KeyCode::Char('r'), plain, 0), KeyEvent::new(KeyCode::Char('r'), plain)),
            (input(KeyCode::Char('a'), shifted_control, 1), KeyEvent::new(KeyCode::Char('A'), control)),
            (input(KeyCode::BackTab, shift, 2), KeyEvent::new(KeyCode::BackTab, plain)),
            (input(KeyCode::Up, shift, 3), KeyEvent::new(KeyCode::Up, shift)),
            (input(KeyCode::F(2), control, 4), KeyEvent::new(KeyCode::F(2), control)),
            if matches!(corpus, Corpus::Unicode) {
                (input(KeyCode::Char('é'), shift, 5), KeyEvent::new(KeyCode::Char('É'), plain))
            } else {
                (input(KeyCode::Char('z'), shift, 5), KeyEvent::new(KeyCode::Char('Z'), plain))
            },
            if matches!(corpus, Corpus::Unicode) {
                (input(KeyCode::Char('ß'), shifted_control, 6), KeyEvent::new(KeyCode::Char('ß'), shifted_control))
            } else {
                (input(KeyCode::Char('s'), shifted_control, 6), KeyEvent::new(KeyCode::Char('S'), control))
            },
            if matches!(corpus, Corpus::Unicode) {
                (input(KeyCode::Char('م'), shift, 7), KeyEvent::new(KeyCode::Char('م'), plain))
            } else {
                (input(KeyCode::Char('m'), shift, 7), KeyEvent::new(KeyCode::Char('M'), plain))
            },
        ];
        let bindings = rows.iter().cycle().take(count).map(|(binding, _)| *binding).collect();
        let expected = events_digest(rows.iter().cycle().take(count).map(|(_, expected)| *expected));
        (Self { bindings, events: Vec::with_capacity(count) }, expected)
    }

    pub(crate) fn len(&self) -> u64 { self.bindings.len() as u64 }

    pub(crate) fn measure(&mut self) {
        self.events.clear();
        self.events.extend(self.bindings.iter().map(KeyEvent::from));
        black_box(&self.events);
    }

    pub(crate) fn digest(&self) -> u64 { events_digest(self.events.iter().copied()) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn events_digest(events: impl Iterator<Item = KeyEvent>) -> u64 {
    let mut hash = Xxh3Default::new();
    for event in events {
        let code = match event.code {
            KeyCode::Char(character) => u32::from(character),
            KeyCode::BackTab => 0x11_0000,
            KeyCode::Up => 0x11_0001,
            KeyCode::F(number) => 0x11_0100 + u32::from(number),
            _ => u32::MAX,
        };
        let kind = match event.kind {
            KeyEventKind::Press => 0,
            KeyEventKind::Repeat => 1,
            KeyEventKind::Release => 2,
        };
        hash.update(&code.to_le_bytes());
        hash.update(&[event.modifiers.bits(), event.state.bits(), kind]);
    }
    hash.digest()
}
