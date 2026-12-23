use core::{fmt, iter};

use itertools::Itertools as _;
use uom::si::Dimension;
use uom::typenum::Integer as _;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Causality {
    Parameter,
    Input,
    Output,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Port {
    pub name: String,
    pub causality: Causality,
    pub reference: usize,
    pub kind: Kind,
    pub start: Option<f64>,
}

#[derive(Debug, Clone, Copy, PartialEq, derive_more::Display)]
#[display("{}", fmt::from_fn(|formatter| {
    let symbols = iter::zip(["kg", "m", "s", "A", "K", "mol", "cd", "rad"], exponents).filter(|&(_, &exponent)| exponent != 0).format_with(" ", |(symbol, exponent), write| match *exponent {
        1 => write(&symbol),
        _ => write(&format_args!("{symbol}^{exponent}")),
    });
    let base = fmt::from_fn(|written| match exponents {
        [0, 0, 0, 0, 0, 0, 0, 0] => written.write_str("1"),
        _ => write!(written, "{symbols}"),
    });
    match (*factor, *offset) {
        (1.0, 0.0) => write!(formatter, "{base}"),
        (1.0, _) => write!(formatter, "{base} + {offset}"),
        (_, 0.0) => write!(formatter, "{factor} {base}"),
        (_, _) => write!(formatter, "{factor} {base} + {offset}"),
    }
}))]
pub struct BaseUnit {
    pub exponents: [i32; 8],
    pub factor: f64,
    pub offset: f64,
}

impl BaseUnit {
    #[must_use]
    pub const fn of<D>() -> Self
    where D: Dimension + ?Sized {
        Self { exponents: [D::M::I32, D::L::I32, D::T::I32, D::I::I32, D::Th::I32, D::N::I32, D::J::I32, 0], factor: 1.0, offset: 0.0 }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Kind {
    #[display("real{}", fmt::from_fn(|formatter| _0.map_or(Ok(()), |unit| write!(formatter, " in {unit}"))))]
    Real(Option<BaseUnit>),
    Integer,
    Boolean,
}

impl Kind {
    #[must_use]
    pub const fn base_conversion(self) -> (f64, f64) {
        match self {
            Self::Real(Some(unit)) => (unit.factor, unit.offset),
            Self::Real(None) | Self::Integer | Self::Boolean => (1.0, 0.0),
        }
    }

    #[must_use]
    pub fn conversion(self, target: Self) -> Option<(f64, f64)> {
        match (self, target) {
            (Self::Real(Some(from)), Self::Real(Some(to))) => {
                let unit = to.factor;
                let scale = from.factor / unit;
                let shift = match from.offset - to.offset {
                    difference if difference.is_finite() => difference / unit,
                    _ => from.offset / unit - to.offset / unit,
                };
                (from.exponents == to.exponents && scale.is_finite() && scale != 0.0 && shift.is_finite()).then_some((scale, shift))
            }
            (Self::Real(None), Self::Real(_)) | (Self::Real(_), Self::Real(None)) | (Self::Integer, Self::Integer) | (Self::Boolean, Self::Boolean) => Some((1.0, 0.0)),
            (Self::Real(_), Self::Integer | Self::Boolean) | (Self::Integer, Self::Real(_) | Self::Boolean) | (Self::Boolean, Self::Real(_) | Self::Integer) => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, derive_more::Display)]
#[display("port {reference} of subsystem {subsystem}")]
pub struct Endpoint {
    pub subsystem: usize,
    pub reference: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Connection {
    pub source: Endpoint,
    pub target: Endpoint,
}
