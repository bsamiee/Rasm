#![cfg_attr(dylint_lib = "taraz", allow(discarded_error, forwarding_function, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

extern crate core as language; //~ needless_import_rename

use core::cell::UnsafeCell as Cell; //~ needless_import_rename
use core::cmp::{Reverse as Flipped, *}; //~ needless_import_rename
use core::fmt::{self as format, Error, Write as _}; //~ needless_import_rename

#[rustfmt::skip]
use core::hint::black_box as black_box; //~ needless_import_rename
use core::mem::{
    drop as discard, //~ needless_import_rename
    take as taken,   //~ needless_import_rename
};
use core::sync::atomic::{AtomicU32, Ordering as Atomic}; //~ needless_import_rename
use std::collections::BTreeMap as Map; //~ needless_import_rename
use std::ffi::{self, OsStr};
use std::io::{
    Error as IoError, //~ needless_import_rename
    ErrorKind,
    Result as IoResult, //~ needless_import_rename
};
use std::process::ExitCode;
use std::sync::Arc as Shared; //~ needless_import_rename
use std::time::Instant as Clock; //~ needless_import_rename
use std::vec::Vec as Items; //~ needless_import_rename

use ::tokio::fs::DirEntry;

use self::tokio as runtime; //~ needless_import_rename

// --- [MODULES] -------------------------------------------------------------------------

mod paired {
    use std::fmt::Error as FormatError; //~ needless_import_rename
    use std::io::Error as SystemError; //~ needless_import_rename

    // --- [OPERATIONS] ------------------------------------------------------------------

    pub(crate) fn joined(format: FormatError, io: &SystemError) -> bool { format == FormatError && io.raw_os_error().is_none() }
}

mod tokio {

    // --- [OPERATIONS] ------------------------------------------------------------------

    pub(crate) const fn local() -> bool { true }
}

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
struct Instant;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [IMPORTED_NAMES]

fn dropped() -> bool {
    use std::rc::*;
    use std::sync::Weak as Detached; //~ needless_import_rename
    Detached::<u8>::new().upgrade().is_none() && Weak::<u8>::new().upgrade().is_none()
}

fn elapsed(start: Option<Clock>, local: &Instant) -> bool { start.is_some_and(|start| start.duration_since(start).is_zero()) && format!("{local:?}").is_empty() }

const fn failed(error: IoError) -> IoResult<()> { Err(error) }

fn loaded(counter: &AtomicU32) -> bool { max(counter.load(Atomic::Relaxed), 1).cmp(&1) == Ordering::Equal }

fn native() -> [usize; 3] { [OsStr::new("x").len(), ffi::OsString::new().len(), usize::from(language::mem::needs_drop::<String>())] }

fn ranked() -> bool { Flipped(1) < Reverse(0) && runtime::local() && size_of::<DirEntry>() > 0 }

fn rendered(map: &Map<u32, u32>) -> Result<String, Error> {
    let mut text = String::new();
    write!(text, "{}", map.len())?;
    Ok(text)
}

fn shown(value: &dyn format::Display) -> String { value.to_string() }

const fn fmt() -> u32 { 1 }

const fn waited() -> bool {
    use core::time::Duration as Span; //~ needless_import_rename
    Span::from_secs(1).is_zero()
}

// --- [SHADOWING]

fn closure_shadow(values: Vec<String>) -> Vec<usize> {
    values
        .into_iter()
        .map(|drop| {
            let length = drop.len();
            discard(drop);
            length
        })
        .collect()
}

fn generic_shadow<Vec>(value: Vec) -> (Vec, Items<u8>) { (value, Items::new()) }

fn implicit_shadow<Write>(value: Write) -> Write {
    use core::fmt::Write as TextWrite; //~ needless_import_rename
    let mut text = String::new();
    let _ = text.write_str("x");
    let result: Write = value;
    black_box(text);
    result
}

fn later_binding() {
    use core::mem::take as removed; //~ needless_import_rename
    let mut values = vec![1_u8];
    let previous = removed(&mut values);
    let take = values.len();
    black_box((previous, take));
}

fn local_shadow() {
    use core::mem::take as moved; //~ needless_import_rename
    let mut values = vec![1_u8];
    let take = values.len();
    black_box((moved(&mut values), take));
}

fn nested_local_shadow() {
    use core::mem::drop as release; //~ needless_import_rename
    let drop = String::new();
    fn consume(value: String) { release(value); }
    black_box((drop, consume));
}

fn nested_shadow(drop: String) {
    use core::mem::drop as dismiss; //~ needless_import_rename
    fn consume(value: String) { dismiss(value); }
    black_box((drop, consume));
}

fn parameter_shadow(drop: String) { discard(drop); }

fn pattern_shadow(value: Option<String>) {
    if let Some(drop) = value {
        discard(drop);
    }
}

fn shadowed() -> bool {
    #[cfg(all())]
    use core::time::Duration as Span; //~ needless_import_rename
    #[derive(Debug)]
    struct Duration;
    Span::from_secs(1).is_zero() && format!("{Duration:?}").is_empty()
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> ExitCode {
    let shared = Shared::new(AtomicU32::new(0));
    let rendered = rendered(&Map::new()).map_or(0, |text| text.len());
    let flags = [loaded(&shared), elapsed(None, &Instant), waited(), shadowed(), dropped(), taken(&mut vec![1_u8]).is_empty()];
    black_box(&(rendered, native(), shown(&fmt()), Cell::new(0_u8).into_inner(), failed(IoError::from(ErrorKind::NotFound)), paired::joined(Error, &IoError::from(ErrorKind::NotFound))));

    black_box(&(parameter_shadow, local_shadow, closure_shadow, pattern_shadow, generic_shadow::<u8>, implicit_shadow::<u8>, later_binding, nested_shadow, nested_local_shadow));

    ExitCode::from(u8::from(flags.contains(&true) || ranked() || tokio::local()))
}
