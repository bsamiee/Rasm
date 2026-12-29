use core::fmt::{self, Display};

use criterion::Throughput;

use crate::must;

// --- [VALUES] --------------------------------------------------------------------------

const BYTE_UNITS: [(u32, &str); 5] = [(0, "B"), (10, "KiB"), (20, "MiB"), (30, "GiB"), (40, "TiB")];

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Size {
    Count { count: u64, unit: &'static str },
    Bytes(u64),
    Each { count: u64, unit: &'static str, bytes: u64 },
}

impl Display for Size {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match *self {
            Self::Count { count, unit } => write!(f, "{count}-{unit}"),
            Self::Bytes(bytes) => {
                let (shift, unit) = BYTE_UNITS.into_iter().rev().find(|&(shift, _)| bytes != 0 && bytes.trailing_zeros() >= shift).unwrap_or(BYTE_UNITS[0]);
                write!(f, "{}{unit}", bytes >> shift)
            }
            Self::Each { count, unit, bytes } => write!(f, "{}-{}", Self::Count { count, unit }, Self::Bytes(bytes)),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
#[display("{operation}/{regime}/{size}")]
pub struct Id {
    pub operation: &'static str,
    pub regime: &'static str,
    pub size: Size,
}

impl Id {
    #[must_use]
    pub const fn new(operation: &'static str, regime: &'static str, size: Size) -> Self { Self { operation, regime, size } }

    #[track_caller]
    #[must_use]
    pub fn count(operation: &'static str, regime: &'static str, count: impl TryInto<u64, Error: Display>, unit: &'static str) -> Self {
        Self::new(operation, regime, Size::Count { count: must(count.try_into()), unit })
    }
}

impl From<Id> for (Id, Throughput) {
    fn from(value: Id) -> Self {
        let throughput = match value.size {
            Size::Count { count, .. } => Throughput::Elements(count),
            Size::Bytes(bytes) => Throughput::Bytes(bytes),
            Size::Each { count, bytes, .. } => Throughput::Bytes(count * bytes),
        };
        (value, throughput)
    }
}
