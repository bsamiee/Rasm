#![feature(control_flow_into_value, default_field_values, error_reporter, fn_delegation, lock_value_accessors, nonpoison_mutex, sync_nonpoison)]
#![cfg_attr(feature = "routing", feature(associated_type_defaults, integer_casts))]

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "client")]
pub mod client;
pub mod errors;
pub mod handles;
#[cfg(feature = "http")]
pub mod http;
pub mod hub;
mod progress;
pub mod report;
#[cfg(feature = "routing")]
pub mod routing;
pub mod telemetry;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use errors::McpError;
pub use hub::{Connection, Hub, Publisher};
pub use progress::Progress;
pub use rmcp::model::Implementation;
