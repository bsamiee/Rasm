#![cfg_attr(feature = "command", feature(trait_alias))]
#![cfg_attr(any(feature = "command", feature = "process"), feature(error_reporter, try_blocks_heterogeneous))]
#![cfg_attr(feature = "console", feature(deref_patterns))]
#![cfg_attr(any(feature = "tui", feature = "process"), feature(integer_casts))]
#![cfg_attr(all(feature = "process", unix), feature(exit_status_error))]
#![cfg_attr(feature = "tui", feature(control_flow_into_value, current_thread_id, lock_value_accessors, nonpoison_mutex, panic_update_hook, sync_nonpoison))]

// --- [OPERATIONS] ----------------------------------------------------------------------

#[cfg(any(feature = "console", feature = "tui", all(feature = "process", windows)))]
async fn blocking<T>(effect: impl FnOnce() -> T + Send + 'static) -> T
where T: Send + 'static {
    tokio::task::spawn_blocking(effect).await.unwrap_or_else(|failure| std::panic::resume_unwind(failure.into_panic()))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
