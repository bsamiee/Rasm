use core::hint::black_box;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn served() -> u8 { shared::reached().strict_add(2) }

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() { black_box(served()); }

#[path = "single_reader/shared.rs"]
mod shared;
