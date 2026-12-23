#![cfg_attr(dylint_lib = "taraz", allow(single_reader, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::future::ready;
use core::hint::black_box;
use core::panic::Location;

// --- [TYPES] ---------------------------------------------------------------------------

trait Calibration {
    type Value;

    fn adjust(value: Self::Value) -> u64;

    fn current_row(&self) -> u32;
}

struct Gauge {
    level: u32,
}

impl Gauge {
    const fn with(level: u32) -> Self { Self { level } }

    fn raised(&self, step: u32) -> u32 { self.level.strict_add(step) }

    fn lifted(&self, step: u32) -> u32 { self.raised(step) } //~ forwarding_function

    fn level(&self) -> u32 { self.level }

    fn row(&self) -> u32 { self.current_row() }

    #[track_caller]
    fn caller_row(&self) -> u32 { self.current_row() } //~ forwarding_function
}

impl From<u32> for Gauge {
    fn from(value: u32) -> Self { Self::with(value) }
}

impl Calibration for Gauge {
    type Value = u32;

    fn adjust(value: u32) -> u64 { u64::from(value).strict_add(1) }

    #[track_caller]
    fn current_row(&self) -> u32 { Location::caller().line().strict_add(self.level) }
}

impl Calibration for u8 {
    type Value = u32;

    fn adjust(value: u32) -> u64 { u64::from(value.min(u32::from(Self::MAX))) }

    fn current_row(&self) -> u32 { u32::from(*self) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ARGUMENTS_AND_RETURNS]

fn scaled(value: u32, factor: u32) -> u32 { value.strict_mul(factor) }

fn forwarded(value: u32, factor: u32) -> u32 { scaled(value, factor) } //~ forwarding_function

fn swapped(value: u32, factor: u32) -> u32 { scaled(factor, value) } //~ forwarding_function

fn fixed(value: u32) -> u32 { scaled(value, 2) }

fn squared(value: u32) -> u32 { scaled(value, value) }

fn borrowed(bytes: [u8; 4]) -> usize { <[u8]>::len(&bytes) }

fn trimmed(text: &str) -> &str { text.trim() } //~ forwarding_function

fn parsed(text: &str) -> Result<u32, core::num::ParseIntError> { text.parse() }

fn prefix<const N: usize>(bytes: &[u8]) -> &[u8] { bytes.get(..N).unwrap_or(bytes) }

fn signature_bytes(bytes: &[u8]) -> &[u8] { prefix::<2>(bytes) }

fn relayed_prefix<const N: usize>(bytes: &[u8]) -> &[u8] { prefix::<N>(bytes) } //~ forwarding_function

fn calibrated<Format>(value: Format::Value) -> u64
where Format: Calibration {
    Format::adjust(value).strict_mul(2)
}

fn gauge_calibration(value: u32) -> u64 { calibrated::<Gauge>(value) }

fn discarded(value: u32) { scaled(value, value); }

fn widened(value: u32) -> u64 { u64::from(scaled(value, 3)) }

fn noted(value: u32) { black_box(value); }

fn relayed(value: u32) { noted(value) } //~ forwarding_function

// --- [CALLER_LOCATION]

fn defined_here() -> &'static Location<'static> { Location::caller() }

#[track_caller]
fn defined_by_caller() -> &'static Location<'static> { Location::caller() } //~ forwarding_function

#[track_caller]
fn caller_line() -> u32 { Location::caller().line() }

fn entry_line() -> u32 { caller_line() }

// --- [CALL_FORMS]

fn countdown(steps: u32) -> u32 { if steps == 0 { 0 } else { countdown(steps.strict_sub(1)) } }

async fn fetched(value: u32) -> u32 { ready(value).await } //~ forwarding_function

async fn awaited(value: u32) -> u32 { fetched(value).await } //~ forwarding_function

macro_rules! forwarder {
    ($name:ident) => {
        fn $name(value: u32) -> u32 { fixed(value) }
    };
}

forwarder!(expanded);

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn tracking_propagates_the_call_site_across_the_trait_implementation() {
    let gauge = Gauge::from(1);
    assert_eq!(gauge.caller_row(), line!().strict_add(gauge.level()));
    assert_ne!(gauge.row(), gauge.current_row());
    assert_ne!(entry_line(), caller_line());
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#[tokio::main]
async fn main() {
    let gauge = Gauge::from(1);
    black_box((forwarded(1, 2), swapped(1, 2), expanded(3), squared(4), borrowed(*b"data"), trimmed(" "), widened(4), countdown(2), gauge.lifted(1), gauge.level()));
    discarded(5);
    relayed(6);
    black_box((defined_here(), defined_by_caller(), entry_line(), caller_line(), gauge.caller_row(), gauge.row()));
    black_box(awaited(7).await);
    black_box((parsed("42").ok(), signature_bytes(b"magic"), relayed_prefix::<1>(b"magic"), gauge_calibration(4), calibrated::<u8>(256)));
}
