use core::{fmt, iter};
use std::borrow::Cow;

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use itertools::Itertools as _;
use serde::{Deserialize, Serialize};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, derive_more::Display)]
#[serde(rename_all = "lowercase")]
#[display(rename_all = "lowercase")]
pub enum Pane {
    Logs,
    Keys,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, derive_more::Display)]
#[serde(rename_all = "kebab-case")]
#[display(rename_all = "kebab-case")]
pub enum Action<K> {
    Quit,
    #[cfg(unix)]
    Suspend,
    Older,
    Newer,
    Newest,
    Verbose,
    Quiet,
    #[serde(untagged)]
    Toggle(Pane),
    #[serde(untagged)]
    Program(K),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Binding<K> {
    pub code: KeyCode,
    #[serde(default = "KeyModifiers::empty")]
    pub modifiers: KeyModifiers,
    pub action: Action<K>,
}

impl<K> From<&Binding<K>> for KeyEvent {
    fn from(value: &Binding<K>) -> Self { normalized(Self::new(value.code, value.modifiers)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub(super) fn normalized(key: KeyEvent) -> KeyEvent {
    match key.code {
        KeyCode::Char(typed)
            if key.modifiers.contains(KeyModifiers::SHIFT)
                && let Some([upper]) = typed.to_uppercase().collect_array() =>
            KeyEvent::new(KeyCode::Char(upper), key.modifiers.difference(KeyModifiers::SHIFT)),
        KeyCode::BackTab => KeyEvent::new(key.code, key.modifiers.difference(KeyModifiers::SHIFT)),
        _ => KeyEvent::new(key.code, key.modifiers),
    }
}

pub(super) fn resolved<K>(program: &[Binding<K>], shown: Option<Pane>) -> impl Iterator<Item = (KeyEvent, Cow<'_, Binding<K>>, bool)>
where K: Clone {
    iter::chain(
        program.iter().map(Cow::Borrowed),
        [
            Binding { code: KeyCode::Char('c'), modifiers: KeyModifiers::CONTROL, action: Action::Quit },
            #[cfg(unix)]
            Binding { code: KeyCode::Char('z'), modifiers: KeyModifiers::CONTROL, action: Action::Suspend },
            Binding { code: KeyCode::F(1), modifiers: KeyModifiers::NONE, action: Action::Toggle(Pane::Keys) },
            Binding { code: KeyCode::F(2), modifiers: KeyModifiers::NONE, action: Action::Toggle(Pane::Logs) },
            Binding { code: KeyCode::PageUp, modifiers: KeyModifiers::SHIFT, action: Action::Older },
            Binding { code: KeyCode::PageDown, modifiers: KeyModifiers::SHIFT, action: Action::Newer },
            Binding { code: KeyCode::End, modifiers: KeyModifiers::SHIFT, action: Action::Newest },
            Binding { code: KeyCode::Up, modifiers: KeyModifiers::SHIFT, action: Action::Verbose },
            Binding { code: KeyCode::Down, modifiers: KeyModifiers::SHIFT, action: Action::Quiet },
        ]
        .map(Cow::Owned),
    )
    .map(move |row| (KeyEvent::from(&*row), active(&row.action, shown), row))
    .filter(move |&(_, active, _)| active || shown == Some(Pane::Keys))
    .map(|(chord, active, row)| (chord, row, active))
}

impl<K> Binding<K> {
    pub(super) fn chord(&self) -> impl fmt::Display {
        fmt::from_fn(|formatter| match self.modifiers {
            KeyModifiers::NONE => fmt::Display::fmt(&self.code, formatter),
            modifiers => write!(formatter, "{modifiers}+{}", self.code),
        })
    }
}

#[must_use]
fn active<K>(action: &Action<K>, shown: Option<Pane>) -> bool {
    match action {
        Action::Older | Action::Newer | Action::Newest | Action::Verbose | Action::Quiet => shown == Some(Pane::Logs),
        #[cfg(unix)]
        Action::Suspend => true,
        Action::Quit | Action::Toggle(_) | Action::Program(_) => true,
    }
}
