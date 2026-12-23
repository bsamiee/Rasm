use core::hint::black_box;

// --- [MODULES] -------------------------------------------------------------------------

#[path = "single_reader/shared.rs"]
mod shared;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn served() -> u8 { shared::reached().strict_add(2) }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() { black_box(served()); }
