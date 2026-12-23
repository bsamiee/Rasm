#![cfg_attr(dylint_lib = "taraz", allow(discarded_error, statement_control_flow, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::cmp::Ordering;
use core::hint::black_box;
use std::collections::{HashSet, VecDeque};

use itertools::Either;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Command {
    Send { signal: Signal },
    Wait,
}

#[derive(Debug, thiserror::Error)]
enum Fault {
    #[error("lost")]
    Lost,
    #[error("busy")]
    Busy,
    #[error("gone")]
    Gone,
    #[error("held at {signal:?}")]
    Held { signal: Signal },
}

#[derive(Debug, thiserror::Error)]
enum Outer {
    #[error("held")]
    Held,
    #[error(transparent)]
    Fault(Fault),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum Signal {
    Start,
    Pause,
    Resume,
    Stop,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FAULT_HANDLING]

const fn enclosed(fault: Fault) -> Outer {
    match fault {
        Fault::Held { signal: _ } => Outer::Held,
        other => Outer::Fault(other),
    }
}

fn recovered(read: Result<u8, Fault>) -> Result<u16, Fault> {
    match read {
        Err(Fault::Held { signal: Signal::Stop }) => Ok(0),
        Err(other) => Err(other),
        Ok(value) => Ok(u16::from(value)),
    }
}

const fn refined(fault: Fault) -> Fault {
    match fault {
        Fault::Busy => Fault::Lost,
        other => other,
    }
}

const fn remapped(read: Result<u8, Fault>) -> Result<u8, Outer> {
    match read {
        Err(Fault::Busy) => Ok(0),
        Err(other) => Err(Outer::Fault(other)), //~ wildcard_workspace_enum_match_arm
        Ok(value) => Ok(value),
    }
}

const fn tagged(fault: Fault) -> Option<Fault> {
    match fault {
        Fault::Lost => None,
        other => Some(other), //~ wildcard_workspace_enum_match_arm
    }
}

const fn weighed(fault: Fault) -> u8 {
    match fault {
        Fault::Busy => 1,
        _ => 0, //~ wildcard_workspace_enum_match_arm
    }
}

fn windowed(read: Result<u8, Fault>) -> Result<u8, Fault> {
    let held = match read {
        Err(Fault::Held { signal: Signal::Stop }) => return Ok(0),
        other => other?,
    };
    Ok(held)
}

// --- [DIRECT_PATTERNS]

const fn armed(signal: Signal, ready: bool) -> u8 {
    match signal {
        Signal::Start if ready => 0,
        _ => 1, //~ wildcard_workspace_enum_match_arm
    }
}

const fn borrowed(signal: &Signal) -> u8 {
    match signal {
        Signal::Resume => 3,
        Signal::Pause => 4,
        &_ => 5, //~ wildcard_workspace_enum_match_arm
    }
}

const fn bound(signal: Signal) -> Signal {
    match signal {
        Signal::Stop => Signal::Start,
        other => other, //~ wildcard_workspace_enum_match_arm
    }
}

const fn foreign(order: Ordering) -> u8 {
    match order {
        Ordering::Less => 0,
        _ => 1,
    }
}

const fn guarded(signal: Signal, armed: bool) -> u8 {
    match signal {
        Signal::Start => 0,
        _ if armed => 1,
        Signal::Pause | Signal::Resume | Signal::Stop => 2,
    }
}

const fn hidden(signal: Signal) -> u8 {
    match signal {
        Signal::Start => 0,
        Signal::Pause | _ => 2,
    }
}

const fn member(reason: taraz_auxiliary::Unanswered) -> u8 {
    match reason {
        taraz_auxiliary::Unanswered::Declined | taraz_auxiliary::Unanswered::Cancelled | taraz_auxiliary::Unanswered::Empty | taraz_auxiliary::Unanswered::Unsupported => 0,
        _ => 1,
    }
}

const fn named(signal: Signal) -> Signal {
    match signal {
        Signal::Stop => Signal::Start,
        other @ (Signal::Start | Signal::Pause | Signal::Resume) => other,
    }
}

const fn stopped(signal: Signal) -> bool {
    match signal {
        Signal::Stop => true,
        _ => false,
    }
}

const fn wildcard(signal: Signal) -> u8 {
    match signal {
        Signal::Start => 0,
        _ => 1, //~ wildcard_workspace_enum_match_arm
    }
}

// --- [NESTED_PATTERNS]

const fn enabled(active: bool, signal: Signal) -> u8 {
    match (active, signal) {
        (false, _) => 0,
        (true, Signal::Start) => 1,
        (true, _) => 2, //~ wildcard_workspace_enum_match_arm
    }
}

const fn nested(value: Option<Signal>) -> u8 {
    match value {
        Some(Signal::Start) => 0,
        Some(_) => 1, //~ wildcard_workspace_enum_match_arm
        None => 2,
    }
}

const fn optional(value: Option<Signal>) -> u8 {
    match value {
        Some(Signal::Start) => 0,
        _ => 1, //~ wildcard_workspace_enum_match_arm
    }
}

const fn outcome(value: Result<Signal, Signal>) -> u8 {
    match value {
        Ok(Signal::Start) => 0,
        Ok(_) | Err(_) => 1, //~ wildcard_workspace_enum_match_arm
    }
}

const fn paired(left: Signal, right: Signal) -> u8 {
    match (left, right) {
        (Signal::Start, Signal::Start) => 0,
        //~vv wildcard_workspace_enum_match_arm
        //~v wildcard_workspace_enum_match_arm
        (..) => 1,
    }
}

const fn paired_count(left: Signal, count: u8) -> u8 {
    match (left, count) {
        (Signal::Start, 0) => 0,
        (Signal::Pause | Signal::Resume | Signal::Stop, count) => count,
        (Signal::Start, _) => 1,
    }
}

const fn routed(lane: Either<(), ()>, signal: Signal) -> u8 {
    match (lane, signal) {
        (Either::Left(()), _) => 0,
        (Either::Right(()), Signal::Start) => 1,
        (Either::Right(()), _) => 2, //~ wildcard_workspace_enum_match_arm
    }
}

const fn sequenced(index: i8, signal: Signal) -> u8 {
    match (index, signal) {
        (-1, Signal::Start) => 1,
        (-1_i8, _) => 2, //~ wildcard_workspace_enum_match_arm
        (0, _) => 3,
        _ => 4, //~ wildcard_workspace_enum_match_arm
    }
}

const fn sent(command: Command) -> u8 {
    match command {
        Command::Send { signal: Signal::Start } => 0,
        Command::Send { signal: _ } => 1, //~ wildcard_workspace_enum_match_arm
        Command::Wait => 2,
    }
}

const fn settled(limit: Option<Signal>, reading: Option<u8>) -> u8 {
    match (limit, reading) {
        (_, None) => 0,
        (None, Some(value)) | (Some(Signal::Start), Some(value)) => value,
        (Some(Signal::Pause | Signal::Resume | Signal::Stop), Some(_)) => 1,
    }
}

const fn unsettled(limit: Option<Signal>, reading: Option<u8>) -> u8 {
    match (limit, reading) {
        (None, Some(_)) | (Some(Signal::Start), None) => 1,
        (_, None) => 0, //~ wildcard_workspace_enum_match_arm
        (Some(Signal::Start), Some(_)) => 2,
        (Some(Signal::Pause | Signal::Resume | Signal::Stop), Some(_)) => 3,
    }
}

// --- [CONDITIONAL_BINDINGS]

const fn chained(signal: Signal, ready: bool) -> u8 {
    //~v wildcard_workspace_enum_match_arm
    if let Signal::Start = signal
        && ready
    {
        0
    } else {
        1
    }
}

const fn if_let(signal: Signal) -> u8 { if let Signal::Start = signal { 0 } else { 1 } } //~ wildcard_workspace_enum_match_arm

const fn if_let_alone(signal: Signal) -> u8 {
    if let Signal::Start = signal {
        return 0;
    }
    1
}

const fn let_else(signal: Signal) -> Option<u8> {
    let Signal::Pause = signal else { return None };
    Some(1)
}

const fn let_else_set(signal: Signal) -> Option<u8> {
    let (Signal::Pause | Signal::Stop) = signal else { return None }; //~ wildcard_workspace_enum_match_arm
    Some(1)
}

const fn paused(signal: Signal) -> bool { if let Signal::Pause = signal { true } else { false } }

// --- [MACRO_EXPANSION]

macro_rules! classified {
    ($signal:expr) => {
        match $signal {
            Signal::Start => 0,
            _ => 1, //~ wildcard_workspace_enum_match_arm
        }
    };
}

const fn every(signal: Signal) -> bool { matches!(signal, Signal::Start | Signal::Pause | Signal::Resume | Signal::Stop) }

const fn expanded(signal: Signal) -> u8 { classified!(signal) }

const fn tested(signal: Signal) -> bool { matches!(signal, Signal::Stop) }

const fn tested_branch(signal: Signal) -> u8 { if !matches!(signal, Signal::Stop) { 0 } else { 1 } } //~ wildcard_workspace_enum_match_arm

const fn tested_constants(signal: Signal) -> bool {
    const REST: Signal = Signal::Stop;
    matches!(signal, Signal::Start | Signal::Pause | Signal::Resume | REST)
}

const fn tested_nested(command: Command) -> bool { matches!(command, Command::Send { signal: Signal::Start | Signal::Pause }) } //~ wildcard_workspace_enum_match_arm

const fn tested_set(signal: Signal) -> bool { matches!(signal, Signal::Start | Signal::Resume) } //~ wildcard_workspace_enum_match_arm

// --- [PREDICATES]

fn compared(signal: Signal) -> u8 { if signal == Signal::Resume { 0 } else { 1 } } //~ wildcard_workspace_enum_match_arm

fn either(left: Signal, right: Signal) -> u8 { if left == Signal::Stop || right == Signal::Pause { 0 } else { 1 } } //~ wildcard_workspace_enum_match_arm

fn looped(mut signal: Signal) -> Signal {
    while signal == Signal::Pause {
        signal = Signal::Resume;
    }
    signal
}

fn negated(signal: Signal) -> u8 { if signal != Signal::Stop { 0 } else { 1 } } //~ wildcard_workspace_enum_match_arm

fn wrapped(command: Command) -> u8 { if command == (Command::Send { signal: Signal::Stop }) { 0 } else { 1 } } //~ wildcard_workspace_enum_match_arm

fn hashed(signals: &HashSet<Signal>) -> u8 { if signals.contains(&Signal::Stop) { 0 } else { 1 } } //~ wildcard_workspace_enum_match_arm

fn held(codes: &[u8]) -> u8 { if codes.contains(&3) { 0 } else { 1 } }

fn listed(left: Signal, right: Signal) -> u8 { if [left, right].contains(&Signal::Stop) { 0 } else { 1 } } //~ wildcard_workspace_enum_match_arm

fn membered(signal: Signal) -> u8 { if [Signal::Start, Signal::Pause].contains(&signal) { 0 } else { 1 } } //~ wildcard_workspace_enum_match_arm

fn ordered(orders: &[Ordering]) -> u8 { if orders.contains(&Ordering::Less) { 0 } else { 1 } }

fn queued(signals: &VecDeque<Signal>) -> u8 { if signals.contains(&Signal::Resume) { 0 } else { 1 } } //~ wildcard_workspace_enum_match_arm

fn swept(signals: &[Signal]) -> u8 {
    if signals.iter().any(|signal| match signal {
        Signal::Stop => true,
        Signal::Start | Signal::Pause | Signal::Resume => false,
    }) {
        0
    } else {
        1
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    black_box(&(
        wildcard,
        bound,
        hidden,
        borrowed,
        named,
        guarded,
        armed,
        sent,
        foreign,
        optional,
        member,
        if_let,
        if_let_alone,
        compared,
        tested_branch,
        let_else,
        let_else_set,
        tested,
        tested_set,
        looped,
        stopped,
        paused,
        nested,
        paired,
        settled,
        unsettled,
        paired_count,
        routed,
        enabled,
        sequenced,
        outcome,
        expanded,
        listed,
        either,
        chained,
        queued,
        held,
        ordered,
        swept,
        membered,
        hashed,
        wrapped,
        negated,
        every,
        tested_nested,
        tested_constants,
        Command::Wait,
        refined,
        enclosed,
        tagged,
        windowed,
        recovered,
        remapped,
        weighed,
        [Fault::Lost, Fault::Busy, Fault::Gone, Fault::Held { signal: Signal::Pause }],
    ));
}
