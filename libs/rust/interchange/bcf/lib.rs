#![feature(default_field_values, mut_restriction, try_blocks_heterogeneous)]

// --- [MODULES] -------------------------------------------------------------------------

mod archive;
mod errors;
mod guid;
pub mod issues;
pub mod markup;
pub mod visualization;
mod xml;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::{Alphabet, BcfError, Collision, Constraint};
pub use guid::{Guid, IfcGuid};
pub use issues::Issues;
pub use xml::Text;
