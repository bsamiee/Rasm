#![cfg_attr(dylint_lib = "taraz", allow(statement_control_flow, stringly_typed_value, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::hint::black_box;
use core::panic::AssertUnwindSafe;
use std::rc::Rc;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
struct Profile {
    name: Option<String>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn named(name: &str) -> u8 {
    let owned = name.to_owned();
    //~v manual_deref_pattern
    match owned.as_str() {
        "a" => 1,
        "b" => 2,
        _ => 0,
    }
}

fn counted(values: &[u8]) -> u8 {
    let owned = values.to_vec();
    if let [first, second] = owned.as_slice() { first.strict_add(*second) } else { 0 } //~ manual_deref_pattern
}

fn leading(values: &[u8]) -> u8 {
    let owned = values.to_vec();
    let [first, ..] = owned.as_slice() else { return 0 }; //~ manual_deref_pattern
    *first
}

fn optional(profile: &Profile) -> u8 {
    //~v manual_deref_pattern
    match profile.name.as_deref() {
        Some("b") => 1,
        Some("c") => 2,
        _ => 0,
    }
}

fn shared(value: &Rc<u8>) -> u8 {
    //~v manual_deref_pattern
    match &**value {
        5 => 1,
        6 => 2,
        _ => 0,
    }
}

fn boxed(value: u8) -> u8 {
    let held = Box::new(value);
    //~v manual_deref_pattern
    match &*held {
        5 => 1,
        6 => 2,
        _ => 0,
    }
}

fn trimmed(name: &str) -> u8 {
    match name.trim() {
        "c" => 1,
        "d" => 2,
        _ => 0,
    }
}

fn reborrowed(value: &&u8) -> u8 {
    match &*value {
        &&5 => 1,
        &&6 => 2,
        _ => 0,
    }
}

fn unwound(value: &AssertUnwindSafe<u8>) -> u8 {
    match &**value {
        7 => 1,
        8 => 2,
        _ => 0,
    }
}

fn unwound_optional(value: Option<AssertUnwindSafe<u8>>) -> u8 {
    match value.as_deref() {
        Some(&7) => 1,
        Some(&8) => 2,
        _ => 0,
    }
}

fn measured(owned: &String, profile: &Profile) -> (usize, usize) {
    let direct = match owned.as_str() {
        "" => 0,
        view => size_of_val(view),
    };
    let contained = match profile.name.as_deref() {
        Some(view) => size_of_val(view),
        None => 0,
    };
    (direct, contained)
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    black_box([named("a"), counted(&[1, 2]), leading(&[3]), optional(&Profile { name: Some(String::from("b")) }), shared(&Rc::new(5)), boxed(5), trimmed(" c ")]);
    black_box([reborrowed(&&5), unwound(&AssertUnwindSafe(7)), unwound_optional(Some(AssertUnwindSafe(8)))]);
    black_box(measured(&String::from("longer"), &Profile { name: Some(String::from("name")) }));
}
