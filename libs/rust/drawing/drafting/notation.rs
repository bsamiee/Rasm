use core::any::TypeId;
use core::num::NonZero;
use core::ops::Div;
use core::{fmt, mem};

use itertools::{Itertools as _, Position};
use rasm_drawing::Visibility;
use rust_decimal::RoundingStrategy;
use rust_decimal::prelude::{FromPrimitive as _, ToPrimitive as _};
use uom::Conversion;
use uom::si::angle::{self, degree, minute, radian, second};
use uom::si::f64::{Angle, Area, Length, Ratio, Volume};
use uom::si::length::{self, foot, inch};
use uom::si::ratio::{percent, ratio};
use uom::si::{self, area, volume};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Subdivision {
    Minute,
    Second,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Separator {
    #[display(".")]
    Point,
    #[display(",")]
    Comma,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Grouping {
    #[display("\u{202f}")]
    Space,
    #[display(",")]
    Comma,
    #[display(".")]
    Point,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Sign {
    Negative,
    Explicit,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unit<Quantity> {
    one: Quantity,
    symbol: &'static str,
    separator: &'static str,
}

macro_rules! unit {
    ($($quantity:ident in $module:ident),+) => {$(
        impl Unit<$quantity> {
            #[must_use]
            pub fn new<N>() -> Self
            where N: $module::Unit + Conversion<f64, T = f64> {
                Self { one: $quantity::new::<N>(1.0), symbol: N::abbreviation(), separator: " " }
            }
        }
    )+};
}

unit!(Length in length, Area in area, Volume in volume);

impl Unit<Angle> {
    #[must_use]
    pub fn new<N>() -> Self
    where N: angle::Unit + Conversion<f64, T = f64> + 'static {
        Self {
            one: Angle::new::<N>(1.0),
            symbol: N::abbreviation(),
            separator: match TypeId::of::<N>() {
                unit if [TypeId::of::<degree>(), TypeId::of::<minute>(), TypeId::of::<second>()].contains(&unit) => "",
                _ => " ",
            },
        }
    }
}

#[nutype::nutype(validate(predicate = |step: &rust_decimal::Decimal| step.is_sign_positive() && !step.is_zero()), derive(Debug, Clone, Copy, PartialEq, Eq, Hash))]
pub struct Increment(rust_decimal::Decimal);

#[nutype::nutype(validate(predicate = |denominator: &NonZero<u16>| denominator.is_power_of_two()), derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord))]
pub struct Denominator(NonZero<u16>);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Decimal {
    pub increment: Increment,
    pub leading: Visibility = Visibility::Visible,
    pub trailing: Visibility = Visibility::Visible,
    pub separator: Separator = Separator::Point,
    pub grouping: Option<Grouping> = None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Inches {
    Fractional(Denominator),
    Decimal(Decimal),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Zeros {
    pub feet: Visibility = Visibility::Visible,
    pub inches: Visibility = Visibility::Visible,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Linear {
    Decimal {
        unit: Unit<Length>,
        decimal: Decimal,
        symbol: Visibility = Visibility::Hidden,
    },
    Imperial {
        inches: Inches,
        feet: Option<Zeros> = Some(Zeros { .. }),
    },
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Angular {
    Decimal { unit: Unit<Angle>, decimal: Decimal },
    Sexagesimal { subdivision: Subdivision, decimal: Decimal },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Slope {
    Ratio(Decimal),
    Percent(Decimal),
    Pitch { run: NonZero<u16>, decimal: Decimal },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn decimal(notation: &Decimal, value: f64, sign: Sign) -> impl fmt::Display {
    fmt::from_fn(move |formatter| match rounded(value, notation.increment.into_inner()) {
        None => write!(formatter, "{value}"),
        Some(total) => write!(formatter, "{}{}", signed(total, sign), written(notation, total.abs())),
    })
}

#[must_use]
pub fn quantity<D>(notation: &Decimal, unit: Unit<si::Quantity<D, si::SI<f64>, f64>>, symbol: Visibility, value: si::Quantity<D, si::SI<f64>, f64>, sign: Sign) -> impl fmt::Display
where
    D: si::Dimension + ?Sized,
    si::Quantity<D, si::SI<f64>, f64>: Div<Output = Ratio>,
{
    let number = decimal(notation, (value / unit.one).get::<ratio>(), sign);
    fmt::from_fn(move |formatter| match symbol {
        Visibility::Visible => write!(formatter, "{number}{}{}", unit.separator, unit.symbol),
        Visibility::Hidden => write!(formatter, "{number}"),
    })
}

#[must_use]
pub fn linear(notation: &Linear, length: Length, sign: Sign) -> impl fmt::Display {
    fmt::from_fn(move |formatter| match *notation {
        Linear::Decimal { unit, decimal: digits, symbol } => write!(formatter, "{}", quantity(&digits, unit, symbol, length, sign)),
        Linear::Imperial { inches, feet } => {
            let value = length.get::<inch>();
            let step = match inches {
                Inches::Fractional(denominator) => rust_decimal::Decimal::ONE / rust_decimal::Decimal::from(denominator.into_inner().get()),
                Inches::Decimal(digits) => digits.increment.into_inner(),
            };
            let shown = |magnitude: rust_decimal::Decimal, lead: Visibility| {
                fmt::from_fn(move |rendered| match inches {
                    Inches::Fractional(denominator) => {
                        let (whole, parts) = (magnitude.trunc(), denominator.into_inner());
                        match (
                            (magnitude.fract() * rust_decimal::Decimal::from(parts.get()))
                                .to_u16()
                                .and_then(NonZero::new)
                                .map(|top| (top.get() >> top.trailing_zeros(), parts.get() >> top.trailing_zeros())),
                            lead,
                        ) {
                            (Some((top, bottom)), Visibility::Hidden) if whole.is_zero() => write!(rendered, "{top}/{bottom}"),
                            (Some((top, bottom)), Visibility::Visible | Visibility::Hidden) => write!(rendered, "{whole} {top}/{bottom}"),
                            (None, Visibility::Visible | Visibility::Hidden) => write!(rendered, "{whole}"),
                        }
                    }
                    Inches::Decimal(digits) => write!(rendered, "{}", written(&digits, magnitude)),
                })
            };
            match rounded(value, step).zip(rounded(Length::new::<foot>(1.0).get::<inch>(), rust_decimal::Decimal::ONE)) {
                None => write!(formatter, "{value}"),
                Some((total, per_foot)) => {
                    let (magnitude, mark) = (total.abs(), signed(total, sign));
                    let (count, rest) = split(magnitude, per_foot);
                    match (feet, count.is_zero()) {
                        (None, _) | (Some(Zeros { feet: Visibility::Hidden, .. }), true) => write!(formatter, "{mark}{}\"", shown(magnitude, Visibility::Hidden)),
                        (Some(Zeros { inches: Visibility::Hidden, .. }), _) if rest.is_zero() => write!(formatter, "{mark}{count}'"),
                        (Some(Zeros { feet: Visibility::Visible, .. }), _) | (Some(Zeros { feet: Visibility::Hidden, .. }), false) =>
                            write!(formatter, "{mark}{count}'-{}\"", shown(rest, Visibility::Visible)),
                    }
                }
            }
        }
    })
}

#[must_use]
pub fn angular(notation: &Angular, angle: Angle, sign: Sign) -> impl fmt::Display {
    fmt::from_fn(move |formatter| match *notation {
        Angular::Decimal { unit, decimal: digits } => write!(formatter, "{}", quantity(&digits, unit, Visibility::Visible, angle, sign)),
        Angular::Sexagesimal { subdivision, decimal: digits } => {
            let finest = match subdivision {
                Subdivision::Minute => Unit::<Angle>::new::<minute>(),
                Subdivision::Second => Unit::<Angle>::new::<second>(),
            };
            let value = (angle / finest.one).get::<ratio>();
            let places = [Unit::<Angle>::new::<degree>(), Unit::<Angle>::new::<minute>(), Unit::<Angle>::new::<second>()]
                .try_map(|unit| rounded((unit.one / finest.one).get::<ratio>(), rust_decimal::Decimal::ONE).map(|size| (size, unit.symbol)));
            match rounded(value, digits.increment.into_inner()).zip(places) {
                None => write!(formatter, "{value}"),
                Some((total, places)) => {
                    let numbers = places.into_iter().take_while(|(size, _)| !size.is_zero()).scan(total.abs(), |held, (size, mark)| {
                        let (place, rest) = split(*held, size);
                        Some((mem::replace(held, rest), place, mark))
                    });
                    write!(
                        formatter,
                        "{}{}",
                        signed(total, sign),
                        numbers.with_position().format_with("", |(position, (held, place, mark)), emit| match position {
                            Position { is_last: true, .. } => emit(&format_args!("{}{mark}", written(&digits, held))),
                            Position { is_last: false, .. } => emit(&format_args!("{place}{mark}")),
                        })
                    )
                }
            }
        }
    })
}

#[must_use]
pub fn bearing(notation: &Angular, azimuth: Angle) -> impl fmt::Display {
    let [half, full] = [Angle::HALF_TURN, Angle::FULL_TURN];
    let quarter = half / 2.0;
    let quadrant = match Angle::new::<radian>(azimuth.get::<radian>().rem_euclid(full.get::<radian>())) {
        turned if turned < quarter => Some(('N', turned, 'E')),
        turned if turned < half => Some(('S', half - turned, 'E')),
        turned if turned < half + quarter => Some(('S', turned - half, 'W')),
        turned if turned <= full => Some(('N', full - turned, 'W')),
        _ => None,
    };
    fmt::from_fn(move |formatter| match quadrant {
        None => write!(formatter, "{}", angular(notation, azimuth, Sign::Negative)),
        Some((meridian, reduced, departure)) => write!(formatter, "{meridian} {} {departure}", angular(notation, reduced, Sign::Negative)),
    })
}

#[must_use]
pub fn slope(notation: &Slope, gradient: Ratio) -> impl fmt::Display {
    let rise = gradient.abs();
    fmt::from_fn(move |formatter| match *notation {
        Slope::Ratio(digits) => write!(formatter, "1:{}", decimal(&digits, rise.get::<ratio>().recip(), Sign::Negative)),
        Slope::Percent(digits) => write!(formatter, "{}%", decimal(&digits, rise.get::<percent>(), Sign::Negative)),
        Slope::Pitch { run, decimal: digits } => write!(formatter, "{}:{run}", decimal(&digits, rise.get::<ratio>() * f64::from(run.get()), Sign::Negative)),
    })
}

fn rounded(value: f64, step: rust_decimal::Decimal) -> Option<rust_decimal::Decimal> {
    rust_decimal::Decimal::from_f64(value)?.checked_div(step)?.round_dp_with_strategy(0, RoundingStrategy::MidpointAwayFromZero).checked_mul(step)
}

fn split(value: rust_decimal::Decimal, radix: rust_decimal::Decimal) -> (rust_decimal::Decimal, rust_decimal::Decimal) {
    let rest = value % radix;
    (((value - rest) / radix).trunc(), rest)
}

const fn signed(value: rust_decimal::Decimal, sign: Sign) -> &'static str {
    match (sign, value.is_zero(), value.is_sign_negative()) {
        (Sign::Negative | Sign::Explicit, true, _) | (Sign::Negative, false, false) => "",
        (Sign::Negative | Sign::Explicit, false, true) => "-",
        (Sign::Explicit, false, false) => "+",
    }
}

fn written(notation: &Decimal, magnitude: rust_decimal::Decimal) -> impl fmt::Display + use<> {
    let Decimal { leading, trailing, separator, grouping, .. } = *notation;
    let shown = match trailing {
        Visibility::Visible => magnitude,
        Visibility::Hidden => magnitude.normalize(),
    };
    let (places, digits) = (shown.scale(), shown.mantissa().unsigned_abs());
    let divisor = 10_u128.pow(places);
    let (integer, fraction) = (digits / divisor, digits % divisor);
    let groups = (!matches!((leading, places, integer), (Visibility::Hidden, 1.., 0))).then(|| grouping.and_then(|_| integer.checked_ilog(1000)).unwrap_or_default());
    fmt::from_fn(move |formatter| {
        groups
            .into_iter()
            .flat_map(|count| (0..=count).rev().map(move |power| (power, grouping.filter(|_| power < count))))
            .try_for_each(|(power, mark)| match mark {
                None => write!(formatter, "{}", integer / 1000_u128.pow(power)),
                Some(mark) => write!(formatter, "{mark}{:03}", integer / 1000_u128.pow(power) % 1000),
            })
            .and_then(|()| NonZero::new(places).map_or(Ok(()), |width| write!(formatter, "{separator}{fraction:0width$}", width = width.get().strict_cast::<usize>())))
    })
}
