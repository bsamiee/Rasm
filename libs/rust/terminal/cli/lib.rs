#![cfg_attr(feature = "command", feature(trait_alias))]
#![cfg_attr(all(feature = "command", windows), feature(windows_process_exit_code_from))]
#![cfg_attr(any(feature = "command", feature = "process"), feature(error_reporter, try_blocks_heterogeneous))]
#![cfg_attr(feature = "console", feature(deref_patterns, type_changing_struct_update))]
#![cfg_attr(any(feature = "tui", feature = "process"), feature(integer_casts))]
#![cfg_attr(all(feature = "process", unix), feature(exit_status_error))]
#![cfg_attr(feature = "tui", feature(current_thread_id, lock_value_accessors, nonpoison_mutex, panic_update_hook, sync_nonpoison))]

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "command")]
pub mod command;
#[cfg(feature = "console")]
pub mod console;
#[cfg(feature = "process")]
pub mod process;
#[cfg(feature = "settings")]
pub mod settings;
#[cfg(all(unix, feature = "stdio"))]
pub mod stdio;
#[cfg(feature = "tui")]
pub mod tui;
#[cfg(any(feature = "console", feature = "tui", feature = "process"))]
mod worker;
