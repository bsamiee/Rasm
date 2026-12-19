use core::fmt::Display;
use std::borrow::Cow;
use std::io;

use itertools::Itertools as _;
use nonempty_collections::NEVec;

use crate::Id;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Refuse<T> {
    fn or_refuse(self, fact: &'static str) -> Result<T, Refused>;
}

impl<T, E> Refuse<T> for Result<T, E>
where E: Display
{
    fn or_refuse(self, fact: &'static str) -> Result<T, Refused> { self.map_err(|error| Refused::from(format!("{fact}: {error}"))) }
}

impl<T> Refuse<T> for Option<T> {
    fn or_refuse(self, fact: &'static str) -> Result<T, Refused> { self.ok_or_else(|| Refused::from(fact)) }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum Refused {
    #[error("check ran with no output of a call")]
    Uncalled,
    #[error("{fact} at {path}")]
    Output { fact: &'static str, path: serde_path_to_error::Path, source: serde_json::Error },
    #[error("{fact}")]
    Predicate { fact: Cow<'static, str> },
    #[error("{fact}: {actual} is not within {tolerance} of {expected}")]
    Approximation { fact: &'static str, actual: f64, expected: f64, tolerance: f64 },
}

impl Refused {
    pub fn unless(holds: bool, fact: &'static str) -> Result<(), Self> { holds.ok_or(Self::from(fact)) }

    pub fn near(actual: f64, expected: f64, tolerance: f64, fact: &'static str) -> Result<(), Self> {
        ((actual - expected).abs() <= tolerance).ok_or(Self::Approximation { fact, actual, expected, tolerance })
    }

    pub fn equal<T>(actual: T, expected: T, fact: &'static str) -> Result<(), Self>
    where T: PartialEq + Display {
        (actual == expected).ok_or_else(move || Self::from(format!("{fact}: {actual} in place of {expected}")))
    }

    pub fn joined<E>(fact: &'static str, errors: impl IntoIterator<Item = E>) -> Self
    where E: Display {
        Self::from(format!("{fact}: {}", errors.into_iter().format("; ")))
    }

    pub fn joining<E>(fact: &'static str) -> impl FnOnce(E) -> Self
    where E: IntoIterator<Item: Display> {
        move |errors| Self::joined(fact, errors)
    }
}

impl From<&'static str> for Refused {
    fn from(value: &'static str) -> Self { Self::Predicate { fact: value.into() } }
}

impl From<String> for Refused {
    fn from(value: String) -> Self { Self::Predicate { fact: value.into() } }
}

#[derive(Debug, thiserror::Error)]
#[error(transparent)]
pub struct BenchError(Box<Fault>);

impl From<Fault> for BenchError {
    fn from(value: Fault) -> Self { Self(Box::new(value)) }
}

impl From<io::Error> for BenchError {
    fn from(value: io::Error) -> Self { Fault::Io(value).into() }
}

impl From<NEVec<Self>> for BenchError {
    fn from(value: NEVec<Self>) -> Self { Fault::Cases { refusals: value }.into() }
}

#[derive(Debug, thiserror::Error)]
pub(crate) enum Fault {
    #[error("{id} is declared twice, and Criterion would merge both histories under it")]
    Repeated { id: Id },
    #[error("{id}: {refusal}")]
    Refused { id: Id, refusal: Refused },
    #[error("{id} met a host I/O failure")]
    Host { id: Id, source: io::Error },
    #[error("{} refusals across the selected cases:\n{}", refusals.len(), refusals.iter().format("\n"))]
    Cases { refusals: NEVec<BenchError> },
    #[error("{id} digest {actual:016x} differs from its first call's {expected:016x}")]
    Digest { id: Id, expected: u64, actual: u64 },
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[error("{id} {reason}")]
    Counters { id: Id, reason: CounterFault },
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    #[error("process hardware counters are unavailable on this platform")]
    CounterUnsupported,
    #[error("no case matches filter {filter}")]
    Unmatched { filter: String },
    #[error(transparent)]
    Io(io::Error),
}

impl Fault {
    pub(crate) fn host(id: Id) -> impl FnOnce(io::Error) -> Self { move |source| Self::Host { id, source } }
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
#[derive(Debug, thiserror::Error)]
pub(crate) enum CounterFault {
    #[cfg(target_os = "linux")]
    #[error("counters ran {running_ns} of {enabled_ns} enabled nanoseconds, so the kernel multiplexed them")]
    Multiplexed { running_ns: u128, enabled_ns: u128 },
    #[error("read process hardware counters that stood still or ran backwards")]
    Unavailable,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
#[expect(clippy::panic, reason = "A benchmark entry or a harness callback typed as infallible fails the process on a refused measurement")]
pub fn must<T, E>(result: Result<T, E>) -> T
where E: Display {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error}"),
    }
}
