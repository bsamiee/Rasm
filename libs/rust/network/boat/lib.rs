#![feature(mut_restriction)]

// --- [MODULES] -------------------------------------------------------------------------

pub mod access;
pub mod account;
mod client;
pub mod command;
pub mod errors;
pub mod lifecycle;
pub mod snapshots;
mod wait;

// --- [OPERATIONS] ----------------------------------------------------------------------

macro_rules! payload {
    ($field:ident) => {{
        #[derive(serde::Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Reply<T> {
            $field: T,
        }
        |reply: Reply<_>| reply.$field
    }};
}

pub(crate) use payload;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use client::{Client, ConnectionError, ENDPOINT, SandboxClient};
pub use errors::{ErrorKind, ProviderError};
pub use lifecycle::{CreateSandbox, MachineSize, Sandbox, SandboxState};
pub use wait::Wait;
