// --- [MODULES] -------------------------------------------------------------------------

mod access;
mod publication;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use access::{lock, read_optional, read_text_optional, try_lock};
pub use publication::{Publication, write_atomic};
