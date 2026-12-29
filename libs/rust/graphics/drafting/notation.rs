use core::cmp::Ordering;
use core::fmt;
use core::num::NonZero;
use core::ops::Div;

use rasm_drawing::Visibility;
use rust_decimal::RoundingStrategy;
use rust_decimal::prelude::{FromPrimitive as _, ToPrimitive as _};
use uom::Conversion;
use uom::si::angle::{self, degree, minute, radian, second};
use uom::si::f64::{Angle, Area, Length, Ratio, Volume};
use uom::si::length::{self, foot, inch};
use uom::si::ratio::{percent, ratio};
use uom::si::{self, Unit as _, area, volume};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unit<Quantity> {
    one: Quantity,
    symbol: &'static str,
    separator: &'static str,
}

macro_rules! unit {
    ($($quantity:ident in $module:ident $([$($adjoining:ty),+])?),+) => {$(
        impl Unit<$quantity> {
            #[must_use]
            pub fn new<N>() -> Self
            where N: $module::Unit + Conversion<f64, T = f64> {
                let symbol = N::abbreviation();
                let separator = match symbol {
                    symbol if [$($(<$adjoining>::abbreviation()),+)?].contains(&symbol) => "",
                    _ => " ",
                };
                Self { one: $quantity::new::<N>(1.0), symbol, separator }
            }
        }
    )+};
}

unit!(Length in length, Area in area, Volume in volume, Angle in angle [degree, minute, second]);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Grouping {
    #[display("\u{202f}")]
    Space,
    #[display(",")]
    Comma,
    #[display(".")]
    Point,
}

#[nutype::nutype(validate(predicate = |step: &rust_decimal::Decimal| step.is_sign_positive() && !step.is_zero()), derive(Debug, Clone, Copy, PartialEq, Eq, Hash))]
pub struct Increment(rust_decimal::Decimal);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Separator {
    #[display(".")]
    Point,
    #[display(",")]
    Comma,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Sign {
    Negative,
    Explicit,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Decimal {
    pub increment: Increment,
    pub leading: Visibility = Visibility::Visible,
    pub trailing: Visibility = Visibility::Visible,

    pub separator: Separator = Separator::Point,
    pub grouping: Option<Grouping> = None,
}

#[nutype::nutype(validate(predicate = |denominator: &NonZero<u16>| denominator.is_power_of_two()), derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord))]
pub struct Denominator(NonZero<u16>);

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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Subdivision {
    Minute,
    Second,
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

// --- [DECIMALS]

#[must_use]
pub fn decimal(notation: &Decimal, value: f64, sign: Sign) -> impl fmt::Display {
    fmt::from_fn(move |formatter| rounded(formatter, value, notation.increment.into_inner(), sign, |output, magnitude| written(output, *notation, magnitude)))
}

fn rounded(formatter: &mut fmt::Formatter<'_>, value: f64, step: rust_decimal::Decimal, sign: Sign, render: impl FnOnce(&mut fmt::Formatter<'_>, rust_decimal::Decimal) -> fmt::Result) -> fmt::Result {
    let total = rust_decimal::Decimal::from_f64(value).and_then(|number| number.checked_div(step)?.round_dp_with_strategy(0, RoundingStrategy::MidpointAwayFromZero).checked_mul(step));
    match total {
        None => write!(formatter, "{value}"),
        Some(total) => {
            formatter.write_str(match total.cmp(&rust_decimal::Decimal::ZERO) {
                Ordering::Less => "-",
                Ordering::Greater if sign == Sign::Explicit => "+",
                Ordering::Equal | Ordering::Greater => "",
            })?;
            render(formatter, total.abs())
        }
    }
}

fn written(formatter: &mut fmt::Formatter<'_>, Decimal { leading, trailing, separator, grouping, .. }: Decimal, magnitude: rust_decimal::Decimal) -> fmt::Result {
    let shown = match trailing {
        Visibility::Visible => magnitude,
        Visibility::Hidden => magnitude.normalize(),
    };
    match (leading, separator, grouping) {
        (Visibility::Visible, Separator::Point, None) => write!(formatter, "{shown}"),
        (Visibility::Hidden, Separator::Point | Separator::Comma, _) | (Visibility::Visible, Separator::Comma, _) | (Visibility::Visible, Separator::Point, Some(_)) => {
            let (places, digits) = (shown.scale(), shown.mantissa().unsigned_abs());
            let divisor = 10_u128.pow(places);
            let (integer, fraction) = (digits / divisor, digits % divisor);
            _ = (!matches!((leading, places, integer), (Visibility::Hidden, 1.., 0))).then(|| grouped(formatter, integer, grouping)).transpose()?;
            NonZero::new(places).map_or(Ok(()), |width| write!(formatter, "{separator}{fraction:0width$}", width = width.get().strict_cast::<usize>()))
        }
    }
}

fn grouped(formatter: &mut fmt::Formatter<'_>, integer: u128, grouping: Option<Grouping>) -> fmt::Result {
    match grouping.filter(|_| integer >= 1000) {
        None => write!(formatter, "{integer}"),
        Some(mark) => {
            grouped(formatter, integer / 1000, grouping)?;
            write!(formatter, "{mark}{:03}", integer % 1000)
        }
    }
}

// --- [MEASUREMENTS]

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
        Linear::Imperial { inches, feet } => imperial(formatter, length, inches, feet, sign),
    })
}

fn imperial(formatter: &mut fmt::Formatter<'_>, length: Length, inches: Inches, feet: Option<Zeros>, sign: Sign) -> fmt::Result {
    let fraction = |rendered: &mut fmt::Formatter<'_>, magnitude: rust_decimal::Decimal, lead: Visibility, bottom: u16| {
        let whole = magnitude.trunc();
        let numerator = (magnitude.fract() * rust_decimal::Decimal::from(bottom)).to_u16().and_then(NonZero::new);
        match numerator {
            None => write!(rendered, "{whole}"),
            Some(top) => {
                _ = (lead == Visibility::Visible || !whole.is_zero()).then(|| write!(rendered, "{whole} ")).transpose()?;
                let shift = top.trailing_zeros();
                write!(rendered, "{}/{}", top.get() >> shift, bottom >> shift)
            }
        }
    };
    let shown = |magnitude, lead| {
        fmt::from_fn(move |rendered| match inches {
            Inches::Decimal(digits) => written(rendered, digits, magnitude),
            Inches::Fractional(denominator) => fraction(rendered, magnitude, lead, denominator.into_inner().get()),
        })
    };
    let step = match inches {
        Inches::Fractional(denominator) => rust_decimal::Decimal::ONE / rust_decimal::Decimal::from(denominator.into_inner().get()),
        Inches::Decimal(digits) => digits.increment.into_inner(),
    };

    rounded(formatter, length.get::<inch>(), step, sign, |output, magnitude| {
        let parts = feet.map(|zeros| (zeros, split(magnitude, Length::new::<foot>(1.0).get::<inch>()))).filter(|(zeros, (count, _))| zeros.feet == Visibility::Visible || !count.is_zero());
        match parts {
            None => write!(output, "{}\"", shown(magnitude, Visibility::Hidden)),
            Some((zeros, (count, rest))) if zeros.inches == Visibility::Hidden && rest.is_zero() => write!(output, "{count}'"),
            Some((_, (count, rest))) => write!(output, "{count}'-{}\"", shown(rest, Visibility::Visible)),
        }
    })
}

#[must_use]
pub fn angular(notation: &Angular, angle: Angle, sign: Sign) -> impl fmt::Display {
    let sexagesimal = move |formatter: &mut fmt::Formatter<'_>, subdivision, digits: Decimal| {
        let majors = [Unit::<Angle>::new::<degree>(), Unit::<Angle>::new::<minute>()];
        let (finest, majors) = match subdivision {
            Subdivision::Minute => (majors[1], &majors[..1]),
            Subdivision::Second => (Unit::<Angle>::new::<second>(), &majors[..]),
        };
        let value = (angle / finest.one).get::<ratio>();
        rounded(formatter, value, digits.increment.into_inner(), sign, |output, magnitude| {
            let remaining = majors.iter().try_fold(magnitude, |held, unit| {
                let (place, rest) = split(held, (unit.one / finest.one).get::<ratio>());
                write!(output, "{place}{}", unit.symbol)?;
                Ok::<_, fmt::Error>(rest)
            })?;
            written(output, digits, remaining)?;
            output.write_str(finest.symbol)
        })
    };
    fmt::from_fn(move |formatter| match *notation {
        Angular::Decimal { unit, decimal: digits } => write!(formatter, "{}", quantity(&digits, unit, Visibility::Visible, angle, sign)),
        Angular::Sexagesimal { subdivision, decimal: digits } => sexagesimal(formatter, subdivision, digits),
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

fn split(value: rust_decimal::Decimal, radix: f64) -> (rust_decimal::Decimal, rust_decimal::Decimal) {
    let radix = rust_decimal::Decimal::from(radix.round().to_int_saturating::<u32>());
    let rest = value % radix;
    (((value - rest) / radix).trunc(), rest)
}
