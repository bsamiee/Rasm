#![cfg_attr(dylint_lib = "taraz", allow(forwarding_function, single_impl_trait, single_reader, type_alias, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::hint::black_box;
use core::num::{ParseIntError, TryFromIntError};
use std::rc::Rc;

use itertools::Itertools as _;

// --- [TYPES] ---------------------------------------------------------------------------

type Parsed = Result<u8, ParseIntError>;

trait Small {
    fn is_small(&self) -> bool;
}

impl Small for Parsed {
    fn is_small(&self) -> bool { matches!(self, Ok(value) if *value < 9) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OWNED_RESULTS]

fn armed(results: Vec<Parsed>) -> (Vec<Parsed>, Vec<Parsed>) {
    //~v partition_by_result
    results.into_iter().partition(|result| match result {
        Ok(_) => true,
        Err(_) => false,
    })
}

fn called(results: Vec<Parsed>) -> (Vec<Parsed>, Vec<Parsed>) { results.into_iter().partition(|result| Result::is_ok(result)) } //~ partition_by_result

fn closed(results: Vec<Parsed>) -> (Vec<Parsed>, Vec<Parsed>) { results.into_iter().partition(|result| result.is_ok()) } //~ partition_by_result

//~v partition_by_result
fn copied(results: Vec<Result<u8, TryFromIntError>>) -> (Vec<Result<u8, TryFromIntError>>, Vec<Result<u8, TryFromIntError>>) { results.into_iter().partition(|&result| result.is_ok()) }

fn dereferenced(results: Vec<Parsed>) -> (Vec<Parsed>, Vec<Parsed>) { results.into_iter().partition(|result| (*result).is_err()) } //~ partition_by_result

fn matched(results: Vec<Parsed>) -> (Vec<Parsed>, Vec<Parsed>) { results.into_iter().partition(|result| matches!(result, Ok(_))) } //~ partition_by_result

fn named(results: Vec<Parsed>) -> (Vec<Parsed>, Vec<Parsed>) { results.into_iter().partition(passed) } //~ partition_by_result

const fn passed(result: &Parsed) -> bool { result.is_ok() }

fn negated(results: Vec<Parsed>) -> (Vec<Parsed>, Vec<Parsed>) { results.into_iter().partition(|result| !result.as_ref().is_err()) } //~ partition_by_result

fn pathed(results: Vec<Parsed>) -> (Vec<Parsed>, Vec<Parsed>) { results.into_iter().partition(Result::is_err) } //~ partition_by_result

fn qualified(results: Vec<Parsed>) -> (Vec<Parsed>, Vec<Parsed>) { Iterator::partition(results.into_iter(), Result::is_ok) } //~ partition_by_result

// --- [BORROWED_RESULTS]

fn borrowed(results: &[Parsed]) -> (Vec<&Parsed>, Vec<&Parsed>) { results.iter().partition(|result| result.is_ok()) } //~ partition_by_result

fn borrowed_values(results: &[Parsed]) -> (Vec<&u8>, Vec<&ParseIntError>) { results.iter().map(Result::as_ref).partition_result() }

fn shared(results: Vec<Rc<Parsed>>) -> (Vec<Rc<Parsed>>, Vec<Rc<Parsed>>) { results.into_iter().partition(|result| result.is_ok()) }

// --- [VALUE_PREDICATES]

//~v undestructured_closure_parameter
fn compared(values: Vec<u8>) -> (Vec<u8>, Vec<u8>) { values.into_iter().partition(|value| *value > 1) }

fn flagged(results: Vec<Parsed>, ready: bool) -> (Vec<Parsed>, Vec<Parsed>) {
    results.into_iter().partition(|result| match result {
        Ok(_) => ready,
        _ => false,
    })
}

fn guarded(results: Vec<Parsed>) -> (Vec<Parsed>, Vec<Parsed>) { results.into_iter().partition(|result| matches!(result, Ok(value) if *value > 1)) }

fn ranked(results: Vec<Parsed>) -> (Vec<Parsed>, Vec<Parsed>) { results.into_iter().partition(small) }

fn small(result: &Parsed) -> bool { result.is_small() }

fn same_answer(results: Vec<Parsed>) -> (Vec<Parsed>, Vec<Parsed>) {
    results.into_iter().partition(|result| match result {
        Ok(_) => true,
        Err(_) => true,
    })
}

fn sized(values: Vec<u8>) -> (Vec<u8>, Vec<u8>) { values.into_iter().partition(large) }

const fn large(value: &u8) -> bool { *value > 9 }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let parsed = || vec!["1".parse()];
    black_box(&(named(parsed()), pathed(parsed()), closed(parsed()), negated(parsed()), called(parsed()), matched(parsed()), dereferenced(parsed())));
    black_box(&(copied(vec![u8::try_from(1_u16)]), armed(parsed()), qualified(parsed()), borrowed(&parsed()), borrowed_values(&parsed())));
    black_box(&(ranked(parsed()), flagged(parsed(), true), guarded(parsed()), sized(vec![1]), compared(vec![2]), shared(vec![Rc::new("1".parse())]), same_answer(parsed())));
}
