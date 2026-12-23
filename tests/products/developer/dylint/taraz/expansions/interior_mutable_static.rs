#![cfg_attr(dylint_lib = "taraz", allow(single_reader, reason = "each static is read once by design, single_reader has its own fixture"))]

use core::cell::Cell;
use core::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, LazyLock, Mutex};

use clap::Parser;

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use core::sync::atomic::{AtomicU32, Ordering};

    // --- [FIXTURES] --------------------------------------------------------------------

    static TEST_VALUE: AtomicU32 = AtomicU32::new(0);

    // --- [TESTS] -----------------------------------------------------------------------

    #[test]
    fn counted() {
        core::hint::black_box(super::main as fn());
        TEST_VALUE.fetch_add(1, Ordering::Relaxed);
    }
}

// --- [VALUES] --------------------------------------------------------------------------

static GREETING: &str = "hello";

static TABLE: LazyLock<Vec<u32>> = LazyLock::new(|| (1..4).collect());

macro_rules! counter {
    ($name:ident) => {
        static $name: AtomicU32 = AtomicU32::new(0);
    };
}

//~v interior_mutable_static
counter!(CALLS);

//~v interior_mutable_static
static HITS: AtomicU32 = AtomicU32::new(0);

//~v interior_mutable_static
static SHARED: LazyLock<Arc<Mutex<Vec<u8>>>> = LazyLock::new(|| Arc::new(Mutex::new(Vec::new())));

thread_local! {
    //~v interior_mutable_static
    static VISITS: Cell<u32> = const { Cell::new(0) };
    static DEPTH: u32 = const { 1 };
}

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Parser)]
struct Options {
    #[arg(long, default_value_t = 8080)]
    port: u32,
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn counted_directly() {
    static TEST_VALUE: AtomicU32 = AtomicU32::new(0);
    TEST_VALUE.fetch_add(1, Ordering::Relaxed);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#[tokio::main]
async fn main() {
    //~v interior_mutable_static
    static SEEN: AtomicU32 = AtomicU32::new(0);
    SEEN.fetch_add(1, Ordering::Relaxed);
    HITS.fetch_add(1, Ordering::Relaxed);
    CALLS.fetch_add(DEPTH.with(|depth| *depth), Ordering::Relaxed);
    VISITS.set(HITS.load(Ordering::Relaxed));
    match SHARED.lock() {
        Ok(mut bytes) => bytes.push(1),
        Err(poisoned) => poisoned.into_inner().push(1),
    }
    //~v undestructured_closure_parameter
    TABLE.iter().for_each(|limit| {
        HITS.fetch_add(*limit, Ordering::Relaxed);
    });
    HITS.fetch_add(Options::parse_from(["fixture"]).port, Ordering::Relaxed);
    core::hint::black_box(GREETING);
}
