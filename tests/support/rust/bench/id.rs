use core::fmt::{self, Display};

use criterion::Throughput;

pub trait Label {
    fn parts(self) -> (Id, Throughput);
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const BYTE_UNITS: [(u32, &str); 5] = [(0, "B"), (10, "KiB"), (20, "MiB"), (30, "GiB"), (40, "TiB")];

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Size {
    Count { count: u64, unit: &'static str },
    Bytes(u64),
    Each { count: u64, unit: &'static str, bytes: u64 },
}

impl Size {
    #[must_use]
    pub const fn new(count: u64, unit: &'static str) -> Self { Self::Count { count, unit } }

    #[must_use]
    pub const fn each(count: u64, unit: &'static str, bytes: u64) -> Self { Self::Each { count, unit, bytes } }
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Id {
    pub operation: &'static str,
    pub regime: &'static str,
    pub size: Size,
}

impl Id {
    #[must_use]
    pub const fn new(operation: &'static str, regime: &'static str, size: Size) -> Self { Self { operation, regime, size } }
}

impl Display for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { write!(f, "{}/{}/{}", self.operation, self.regime, self.size) }
}

impl Label for Id {
    fn parts(self) -> (Id, Throughput) {
        let throughput = match self.size {
            Size::Count { count, .. } => Throughput::Elements(count),
            Size::Bytes(bytes) => Throughput::Bytes(bytes),
            Size::Each { count, bytes, .. } => Throughput::Bytes(count * bytes),
        };
        (self, throughput)
    }
}

impl Label for (Id, Throughput) {
    fn parts(self) -> (Id, Throughput) { self }
}
