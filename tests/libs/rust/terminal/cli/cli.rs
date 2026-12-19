#![cfg_attr(any(target_vendor = "apple", target_os = "linux"), feature(array_try_map, iter_next_chunk))]
#![cfg_attr(unix, feature(iter_map_windows))]

// --- [COMPOSITION] ---------------------------------------------------------------------

mod command;
mod console;
mod errors;
mod process;
mod tui;
