// --- [MODULES] -------------------------------------------------------------------------

mod access;
mod publication;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use access::{lock, optional, try_lock};
pub use publication::{Publication, write_atomic};
