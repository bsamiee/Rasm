use std::io;

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use rasm_tui::{Action, Binding, Operation, Pane, ScreenError};
use rstest::rstest;
use serde::{Deserialize, Serialize};
use sysexits::ExitCode;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
enum Command {
    RefreshView,
    Logs,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum CodecFailure {
    #[error(transparent)]
    TomlDecode(#[from] toml::de::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    JsonField(#[from] serde_path_to_error::Error<serde_json::Error>),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::plain(KeyCode::Char('a'), KeyModifiers::NONE, KeyCode::Char('a'), KeyModifiers::NONE)]
#[case::accented(KeyCode::Char('é'), KeyModifiers::SHIFT, KeyCode::Char('É'), KeyModifiers::NONE)]
#[case::backtab_control(KeyCode::BackTab, KeyModifiers::SHIFT | KeyModifiers::CONTROL, KeyCode::BackTab, KeyModifiers::CONTROL)]
#[case::arrow(KeyCode::Up, KeyModifiers::SHIFT, KeyCode::Up, KeyModifiers::SHIFT)]
#[case::expansion(KeyCode::Char('ß'), KeyModifiers::SHIFT | KeyModifiers::CONTROL, KeyCode::Char('ß'), KeyModifiers::SHIFT | KeyModifiers::CONTROL)]
fn key_event_preserves_the_intended_chord(#[case] code: KeyCode, #[case] modifiers: KeyModifiers, #[case] expected_code: KeyCode, #[case] expected_modifiers: KeyModifiers) {
    let binding = Binding { code, modifiers, action: Action::Program(Command::RefreshView) };
    assert_eq!(KeyEvent::from(&binding), KeyEvent::new(expected_code, expected_modifiers));
}

#[proptest::property_test]
fn shifted_ascii_letters_preserve_all_other_modifiers(#[strategy = b'a'..=b'z'] letter: u8, #[strategy = 0_u8..64] flags: u8) {
    let others = KeyModifiers::from_bits_truncate(flags).difference(KeyModifiers::SHIFT);
    let binding = Binding { code: KeyCode::Char(char::from(letter)), modifiers: others | KeyModifiers::SHIFT, action: Action::Quit::<Command> };
    proptest::prop_assert_eq!(KeyEvent::from(&binding), KeyEvent::new(KeyCode::Char(char::from(letter.to_ascii_uppercase())), others));
}

#[test]
fn reserved_pane_token_characterizes_untagged_action_precedence() -> Result<(), CodecFailure> {
    let encoded = serde_json::to_string(&Action::Program(Command::Logs))?;
    assert_eq!(encoded, r#""logs""#);
    let mut input = serde_json::Deserializer::from_str(&encoded);
    let action: Action<Command> = serde_path_to_error::deserialize(&mut input)?;
    input.end()?;
    assert_eq!(action, Action::Toggle(Pane::Logs));
    Ok(())
}

#[test]
fn missing_binding_modifiers_decode_as_an_unmodified_key() -> Result<(), CodecFailure> {
    let mut input = serde_json::Deserializer::from_str(r#"{"code":{"Char":"r"},"action":"refresh-view"}"#);
    let binding: Binding<Command> = serde_path_to_error::deserialize(&mut input)?;
    input.end()?;
    assert_eq!(binding, Binding { code: KeyCode::Char('r'), modifiers: KeyModifiers::NONE, action: Action::Program(Command::RefreshView) });
    Ok(())
}

#[test]
fn toml_binding_preserves_explicit_modifier_flags() -> Result<(), CodecFailure> {
    let binding: Binding<Command> = toml::from_str(
        r#"
        code = { Char = "r" }
        modifiers = "CONTROL | SHIFT"
        action = "refresh-view"
    "#,
    )?;
    assert_eq!(binding, Binding { code: KeyCode::Char('r'), modifiers: KeyModifiers::CONTROL | KeyModifiers::SHIFT, action: Action::Program(Command::RefreshView) });
    Ok(())
}

#[test]
fn terminal_error_preserves_io_error_status() {
    assert_eq!(ExitCode::from(ScreenError::Terminal { operation: Operation::Draw, source: io::Error::from(io::ErrorKind::PermissionDenied) }), ExitCode::NoPerm);
}
