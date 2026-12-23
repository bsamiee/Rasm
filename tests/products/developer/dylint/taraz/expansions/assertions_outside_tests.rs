#![cfg_attr(dylint_lib = "taraz", allow(single_reader, reason = "each helper is read once by design, single_reader has its own fixture"))]

use core::hint::black_box;

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(test)]
mod tests {

    // --- [OPERATIONS] ------------------------------------------------------------------

    fn nonempty(values: &[usize]) {
        assert!(!values.is_empty(), "a summation input is present");
    }

    // --- [TESTS] -----------------------------------------------------------------------

    #[test]
    fn asserted() {
        core::hint::black_box(super::main as fn());
        let values = [4, 7];
        nonempty(&values);
        assert_eq!(super::bounded(&values), 11, "the sum of the input values");
    }
}

// --- [VALUES] --------------------------------------------------------------------------

const LIMIT: usize = 8;

const POSITIVE: () = assert!(LIMIT > 0);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
enum Reply {
    Accepted(usize),
    Rejected,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn accepted(reply: &Reply) -> usize {
    core::assert_matches!(reply, Reply::Accepted(_)); //[assertions_outside_tests]~ assertions_outside_tests
    match reply {
        Reply::Accepted(count) => *count,
        Reply::Rejected => 0,
    }
}

fn bounded(values: &[usize]) -> usize {
    assert!(values.len() <= LIMIT, "too many values"); //[assertions_outside_tests]~ assertions_outside_tests
    values.iter().sum()
}

const fn counted(count: usize) -> usize {
    assert!(count > 0, "a count above zero"); //[assertions_outside_tests]~ assertions_outside_tests
    count
}

fn rooted_at_run_time(path: &'static str) -> &'static str {
    assert!(matches!(path.as_bytes(), [b'/', ..]), "a path from `/`"); //[assertions_outside_tests]~ assertions_outside_tests
    path
}

fn compiled() -> usize {
    const { assert!(LIMIT.is_power_of_two()) };
    LIMIT
}

const fn rooted(path: &'static str) -> &'static str {
    assert!(matches!(path.as_bytes(), [b'/', ..]), "a path from `/`");
    path
}

macro_rules! ensured {
    ($condition:expr) => {
        //[assertions_outside_tests]~v assertions_outside_tests
        assert!($condition, "broken")
    };
}

fn wrapped(count: usize) -> usize {
    ensured!(count < LIMIT);
    count
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn asserted_directly() {
    assert_ne!(accepted(&Reply::Accepted(3)), accepted(&Reply::Rejected), "an accepted count differs from a rejection");
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() { black_box(&(POSITIVE, bounded(&[1, 2]), accepted(&Reply::Accepted(1)), accepted(&Reply::Rejected), compiled(), wrapped(1), rooted("/"), rooted_at_run_time("/"), counted(1))); }
