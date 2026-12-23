#![cfg_attr(dylint_lib = "taraz", allow(forwarding_function, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::fmt::Write as _;
use core::future;
use core::hint::black_box;
use core::num::{NonZero, ParseIntError};
use core::pin::pin;

use tokio::pin as pinned; //~ needless_import_rename

// --- [VALUES] --------------------------------------------------------------------------

const WORD: &str = "word";

// --- [TYPES] ---------------------------------------------------------------------------

struct Label(String);

impl Label {
    fn try_new(text: &str) -> Option<Self> { Self::holds(text).then(|| Self(text.to_owned())) }

    const fn holds(text: &str) -> bool { !Self::empty(text) }

    const fn empty(text: &str) -> bool { text.is_empty() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [UNWRAPPING]

macro_rules! required {
    ($value:expr) => {
        //~v expect_used_in_macro
        $value.expect("value is present")
    };
}

macro_rules! required_qualified {
    ($value:expr) => {
        //~v expect_used_in_macro
        Result::expect($value, "value is present")
    };
}

macro_rules! taken {
    ($value:expr) => {
        //~v unwrap_used_in_macro
        $value.unwrap()
    };
}

macro_rules! taken_qualified {
    ($value:expr) => {
        //~v unwrap_used_in_macro
        Option::unwrap($value)
    };
}

fn direct(value: Option<u32>) -> u32 { value.unwrap() }

fn expected(value: Result<u32, ParseIntError>) -> u32 { required!(value) }

fn expected_qualified(value: Result<u32, ParseIntError>) -> u32 { required_qualified!(value) }

fn total(values: &[u32]) -> Option<u32> { values.iter().copied().max() }

fn unwrapped(value: Option<u32>) -> u32 { taken!(value) }

fn unwrapped_qualified(value: Option<u32>) -> u32 { taken_qualified!(value) }

// --- [PANICS]

macro_rules! ensured {
    ($condition:expr) => {
        if !$condition {
            //~v panic_in_macro
            panic!("broken")
        }
    };
}

macro_rules! pending {
    () => {
        //~v panic_in_macro
        todo!()
    };
}

fn checked(value: u32) { ensured!(value > 1) }

fn unfinished() -> u32 { pending!() }

// --- [FORMATTING]

macro_rules! hexadecimal {
    ($out:expr, $value:expr) => {
        //~v use_debug_in_macro
        writeln!($out, "{:x?}", $value)
    };
}

macro_rules! said {
    ($($argument:tt)*) => {
        //~v print_in_macro
        println!($($argument)*)
    };
}

macro_rules! shown {
    ($value:expr) => {
        format!("{:?}", $value)
    };
}

macro_rules! traced {
    ($value:expr) => {
        dbg!($value)
    };
}

macro_rules! written {
    ($out:expr, $value:expr) => {
        //~v use_debug_in_macro
        write!($out, "{:?}/{:?}", $value, 0_u32)
    };
}

fn debugged(value: u32) -> u32 { traced!(value) }

fn printed(value: u32) { said!("{value}") }

fn showing(value: u32) -> String { shown!(value) }

fn writing(out: &mut String, value: u32) -> core::fmt::Result { written!(out, value).and_then(|()| hexadecimal!(out, value)) }

// --- [LITERAL_CONSTRUCTION]

macro_rules! asserted_elsewhere {
    ($text:expr) => {{
        const { assert!(!WORD.is_empty(), "a literal its rule holds") };
        //~vv expect_used_in_macro
        //~v expect_used_in_macro
        NonZero::new($text.len()).expect("a literal its rule holds")
    }};
}

macro_rules! checked_label {
    ($text:expr) => {{
        const { assert!(Label::holds($text), "a valid label") };
        Label::try_new($text).expect("a valid label")
    }};
}

macro_rules! literal {
    ($text:expr) => {
        const { NonZero::new($text.len()).expect("a nonempty literal") }
    };
}

macro_rules! unasserted {
    ($text:expr) => {{
        black_box($text);
        //~v expect_used_in_macro
        NonZero::new($text.len()).expect("a literal its rule holds")
    }};
}

macro_rules! unchecked_label {
    ($predicate:ident, $checked:expr, $text:expr) => {{
        const { assert!(Label::$predicate($checked), "a valid label") };
        //~vv expect_used_in_macro
        //~v expect_used_in_macro
        Label::try_new($text).expect("a valid label")
    }};
}

fn counted() -> NonZero<usize> { literal!("web") }

fn counted_elsewhere(text: &str) -> NonZero<usize> { asserted_elsewhere!(text) }

fn counted_unasserted() -> NonZero<usize> { unasserted!("web") }

fn counted_unrelated_constant() -> NonZero<usize> { asserted_elsewhere!("") }

fn different_input() -> String { unchecked_label!(holds, WORD, "").0 }

fn different_rule() -> String { unchecked_label!(empty, "", "").0 }

fn label() -> (String, String) { (checked_label!(WORD).0, checked_label!("web").0) }

// --- [PINNING]

fn aliased_pinning() {
    let value = future::ready(3);
    pinned!(value); //~ tokio_pin
    black_box(value);
}

fn local_pinning() {
    macro_rules! pin {
        ($value:ident) => {
            let $value = $value;
        };
    }
    let value = future::ready(7);
    pin!(value);
    black_box(&value);
}

fn nested_pinning() {
    //~v tokio_pin
    tokio::pin! {
        let outer = async {
            let inner = future::ready(4);
            pinned!(inner); //~ tokio_pin
            black_box(inner);
        };
        let other = future::ready(5);
    }
    black_box((outer, other));
}

fn pinned_values() {
    let first = future::ready(1);
    let second = future::ready(2);
    tokio::pin!(first, second); //~ tokio_pin
    black_box((first, second));
}

fn standard_pinning() { black_box(pin!(future::ready(6))); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    black_box((label, different_input, different_rule));
    checked(2);
    printed(3);
    black_box(&(unwrapped(Some(1)), expected("2".parse()), debugged(4), total(&[5]), direct(Some(6)), unfinished as fn() -> u32, (showing(7), writing(&mut String::new(), 8))));
    black_box((unwrapped_qualified(Some(1)), expected_qualified("2".parse())));
    black_box((counted(), counted_unasserted(), counted_elsewhere(WORD), counted_unrelated_constant as fn() -> NonZero<usize>));
    pinned_values();
    aliased_pinning();
    nested_pinning();
    standard_pinning();
    local_pinning();
}
