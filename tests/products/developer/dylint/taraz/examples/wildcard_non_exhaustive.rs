#![cfg_attr(dylint_lib = "taraz", allow(statement_control_flow, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::hint::black_box;
use std::collections::HashSet;

use taraz_auxiliary::{Choice, Inner, Outer};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
#[non_exhaustive]
enum LocalChoice {
    First,
    Second,
    Third,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MATCHES]

const fn constant_choices(value: Choice) -> u8 {
    const FIRST: Choice = Choice::First;
    const SECOND: Choice = Choice::Second;
    match value {
        FIRST => 1,
        SECOND => 2,
        _ => 0,
    }
}

const fn inner_wildcard(value: Outer<Inner>) -> u8 {
    match value {
        Outer::Known(Inner::Left) => 1,
        Outer::Known(_) => 2, //~ wildcard_workspace_enum_match_arm
        _ => 0,
    }
}

const fn known_choice(value: Choice) -> u8 {
    match value {
        Choice::First => 1,
        Choice::Second => 2,
        Choice::Third => 3,
        _ => 0,
    }
}

const fn known_outer(value: Outer<Inner>) -> u8 {
    match value {
        Outer::Known(Inner::Left) => 1,
        Outer::Known(Inner::Right) => 2,
        _ => 0,
    }
}

const fn local_choice(value: LocalChoice) -> u8 {
    match value {
        LocalChoice::First => 1,
        _ => 0, //~ wildcard_workspace_enum_match_arm
    }
}

const fn joint_tuple(value: (Choice, Inner)) -> u8 {
    match value {
        (Choice::First, Inner::Left) => 1,
        _ => 0,
    }
}

const fn separate_tuple(value: (Choice, Inner)) -> u8 {
    match value {
        (Choice::First, Inner::Left) => 1,
        (..) => 0, //~ wildcard_workspace_enum_match_arm
    }
}

// --- [BINDINGS]

const fn all_inner_let(value: Option<Inner>) -> u8 {
    let Some(Inner::Left | Inner::Right) = value else { return 0 };
    1
}

const fn direct_let_else(value: Choice) -> u8 {
    let (Choice::First | Choice::Second) = value else { return 0 };
    1
}

const fn nested_let_else(value: Outer<Inner>) -> u8 {
    let Outer::Known(Inner::Left) = value else { return 0 };
    1
}

// --- [PREDICATES]

const fn all_inner(value: Option<Inner>) -> bool { matches!(value, Some(Inner::Left | Inner::Right)) }

fn contains_choice(choices: &HashSet<Choice>) -> u8 { if choices.contains(&Choice::First) { 2 } else { 0 } }

fn equal_choice(value: Choice) -> u8 { if value == Choice::First { 2 } else { 0 } }

const fn matched_choice(value: Choice) -> bool { matches!(value, Choice::First | Choice::Second) }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    black_box(&(
        local_choice,
        known_choice,
        known_outer,
        inner_wildcard,
        separate_tuple,
        joint_tuple,
        direct_let_else,
        nested_let_else,
        constant_choices,
        matched_choice,
        all_inner,
        all_inner_let,
        equal_choice,
        contains_choice,
        [LocalChoice::First, LocalChoice::Second, LocalChoice::Third],
    ));
}
