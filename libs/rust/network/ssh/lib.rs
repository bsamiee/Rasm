// --- [MODULES] -------------------------------------------------------------------------

pub mod forward;
#[cfg(unix)]
mod identity;
#[cfg(unix)]
mod target;

// --- [EXPORTS] -------------------------------------------------------------------------

#[cfg(unix)]
pub use identity::{KeyError, ed25519};
#[cfg(unix)]
pub use target::{Configuration, ForwardAction, HostKeys, Multiplexing, Target};
