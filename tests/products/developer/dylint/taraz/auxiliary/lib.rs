// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum Choice {
    First,
    Second,
    Third,
}

#[derive(Clone, Copy, Debug)]
pub enum Inner {
    Left,
    Right,
}

#[derive(Debug)]
pub enum Unanswered {
    Declined,
    Cancelled,
    Empty,
    Unsupported,
    Abandoned,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy, Debug)]
#[non_exhaustive]
pub enum Outer<Content> {
    Known(Content),
}

#[derive(Debug)]
pub struct Shouted<Text: AsRef<str>>(pub Text);

impl<Text: AsRef<str>> core::fmt::Display for Shouted<Text> {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result { self.0.as_ref().chars().try_for_each(|character| core::fmt::Display::fmt(&character.to_uppercase(), f)) }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[error("single failure")]
pub struct SingleError;

#[derive(Debug, Default, thiserror::Error)]
#[error("open failure")]
#[non_exhaustive]
pub struct OpenError;

#[derive(Debug, thiserror::Error)]
#[error("dropped failure")]
pub struct DroppedError;

#[expect(clippy::empty_drop, reason = "Native destructor classification is the compiler fixture contract")]
impl Drop for DroppedError {
    fn drop(&mut self) {}
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn chosen(choice: Choice) {
    core::assert_matches!(choice, Choice::First | Choice::Second, "a case the suite reading this library expects");
}
