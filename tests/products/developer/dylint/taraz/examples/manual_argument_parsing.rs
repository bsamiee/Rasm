use core::hint::black_box;
use std::env;
use std::ffi::OsString;
use std::process::Command;

use clap::Parser;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Parser)]
struct Arguments {
    path: OsString,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn first() -> Option<String> { env::args().nth(1) } //~ manual_argument_parsing reads process arguments by hand

fn indexed() -> OsString {
    let words = env::args_os().collect::<Vec<_>>();
    words[1].clone() //~ manual_argument_parsing
}

fn indirect() -> Option<String> {
    let read = env::args;
    read().next() //~ manual_argument_parsing
}

fn compared() -> bool { env::args_os().skip(1).any(|word| word == "--help") } //~ manual_argument_parsing

fn split() -> Vec<String> { env::args().skip(1).flat_map(|word| word.split('=').map(str::to_owned).collect::<Vec<_>>()).collect() } //~ manual_argument_parsing

fn raw() -> Vec<OsString> { env::args_os().collect() }

fn reader() -> fn() -> env::Args { env::args }

fn parsed() -> Result<Arguments, clap::Error> { Arguments::try_parse_from(env::args_os()) }

fn forwarded() -> Command {
    let mut command = Command::new("tool");
    command.args(env::args_os().skip(1));
    command
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() { black_box(&(first, raw, reader, compared, split, indexed, indirect, parsed, forwarded)); }
