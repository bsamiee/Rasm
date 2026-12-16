use core::hint::black_box;
use std::env;
use std::ffi::OsString;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn first() -> Option<String> { env::args().nth(1) } //~ manual_argument_parsing reads process arguments by hand

fn raw() -> Vec<OsString> { env::args_os().collect() } //~ manual_argument_parsing

fn reader() -> fn() -> env::Args { env::args } //~ manual_argument_parsing

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() { black_box(&(first, raw, reader)); }
