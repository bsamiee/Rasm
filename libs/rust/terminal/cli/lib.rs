#![cfg_attr(feature = "command", feature(trait_alias))]
#![cfg_attr(feature = "command", feature(error_reporter, try_blocks_heterogeneous))]
#![cfg_attr(feature = "console", feature(deref_patterns, type_changing_struct_update))]
#![cfg_attr(feature = "tui", feature(integer_casts))]
#![cfg_attr(feature = "tui", feature(current_thread_id, lock_value_accessors, nonpoison_mutex, panic_update_hook, sync_nonpoison))]

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "command")]
pub mod command;
#[cfg(feature = "console")]
pub mod console;
#[cfg(feature = "settings")]
pub mod settings;
#[cfg(feature = "tui")]
pub mod tui;
