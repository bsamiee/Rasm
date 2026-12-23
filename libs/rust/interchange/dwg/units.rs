use uom::si::f64::Length;
use uom::si::length::{
    angstrom, astronomical_unit, centimeter, decameter, decimeter, foot, gigameter, hectometer, inch, kilometer, light_year, meter, microinch, micron, mil, mile, millimeter, nanometer, parsec, yard,
};
use uom::si::ratio::ratio;

use crate::CadError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(i16)]
pub enum Measurement {
    English,
    Metric,
}

macro_rules! unit {
    (@scale) => { 1.0 };
    (@scale $scale:expr) => { $scale };
    ($($variant:ident $(= $code:literal)? => $system:ident $unit:ident $(* $scale:expr)?),+ $(,)?) => {
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, strum::FromRepr)]
        #[repr(i16)]
        pub enum Unit {
            $($variant $(= $code)?),+
        }

        impl Unit {
            #[must_use]
            pub const fn measurement(self) -> Measurement {
                match self {
                    $(Self::$variant => Measurement::$system),+
                }
            }

            #[must_use]
            pub fn coordinates(self, length: Length) -> f64 { (length / Length::from(self)).get::<ratio>() }
        }

        impl TryFrom<i16> for Unit {
            type Error = CadError;

            fn try_from(value: i16) -> Result<Self, Self::Error> { Self::from_repr(value).ok_or(CadError::Unit { code: value }) }
        }

        impl From<Unit> for Length {
            fn from(value: Unit) -> Self {
                match value {
                    $(Unit::$variant => Self::new::<$unit>(unit!(@scale $($scale)?))),+
                }
            }
        }
    };
}

unit! {
    Inches = 1 => English inch,
    Feet => English foot,
    Miles => English mile,
    Millimeters => Metric millimeter,
    Centimeters => Metric centimeter,
    Meters => Metric meter,
    Kilometers => Metric kilometer,
    Microinches => English microinch,
    Mils => English mil,
    Yards => English yard,
    Angstroms => Metric angstrom,
    Nanometers => Metric nanometer,
    Microns => Metric micron,
    Decimeters => Metric decimeter,
    Dekameters => Metric decameter,
    Hectometers => Metric hectometer,
    Gigameters => Metric gigameter,
    AstronomicalUnits => English astronomical_unit,
    LightYears => English light_year,
    Parsecs => English parsec,
    UsSurveyFeet => English meter * 1200.0 / 3937.0,
    UsSurveyInches => English meter * 100.0 / 3937.0,
    UsSurveyYards => English meter * 3600.0 / 3937.0,
    UsSurveyMiles => English meter * 6_336_000.0 / 3937.0,
}
