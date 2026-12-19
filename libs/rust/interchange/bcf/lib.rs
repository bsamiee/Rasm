#![feature(mut_restriction, try_blocks_heterogeneous)]

mod errors;
mod guid;
mod issues;
pub mod markup;
pub mod visualization;
mod xml;

pub use errors::{Alphabet, BcfError, Collision, Constraint};
pub use guid::{Guid, IfcGuid};
pub use issues::{Document, Extension, Issues, Project};

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(
    sanitize(trim),
    validate(with = |text: &str| -> Result<(), BcfError> { (!text.is_empty()).ok_or(BcfError::Constrained(Constraint::Text)) }, error = BcfError),
    derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Display, AsRef, Deref, Borrow, FromStr, TryFrom, Into)
)]
pub struct Text(String);
