#![feature(default_field_values, deref_patterns, iterator_try_collect)]

use nonempty_collections::NEVec;
use rasm_proximity::ProximityError;
use rasm_site::{ElevationError, SiteError};
use rasm_solar_geometry::SolarError;
use rasm_weather::{Spectrum, WeatherError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    AdaptiveComfort,
    AshraeLimits,
    DailyRange,
    DeterministicForecast,
    Deviation,
    DewPoint,
    DiffuseIrradiance,
    DirectIrradiance,
    DryBulb,
    EarthSunDistance,
    EnLimits,
    Enthalpy,
    EquivalentTemperature,
    ExtraterrestrialHorizontal,
    ExtraterrestrialNormal,
    GlobalIrradiance,
    HumidityRatio,
    Infrared,
    OutdoorConditions,
    OutdoorObservation,
    Precipitation,
    PredictedMeanVote,
    Pressure,
    PsychrometricState,
    Quantile,
    ReturnLevel,
    Site,
    ThreeForecastHours,
    TwoForecastHours,
    Utci,
    WetBulb,
    WindDirection,
    WindSpeed,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Weather(#[from] WeatherError),
    #[error(transparent)]
    Solar(#[from] SolarError),
    #[error(transparent)]
    Site(#[from] SiteError),
    #[error(transparent)]
    Elevation(#[from] ElevationError),
    #[error(transparent)]
    Time(#[from] jiff::Error),
    #[error(transparent)]
    Integer(#[from] core::num::TryFromIntError),
    #[error("invalid assembly: {0:?}")]
    Assembly(NEVec<ProximityError>),
    #[error("invalid test sky {0}")]
    Kind(u8),
    #[error("expected {0:?} sensor spectrum")]
    Spectrum(Spectrum),
    #[error("missing {0:?}")]
    Missing(Missing),
}

impl From<NEVec<ProximityError>> for Failure {
    fn from(value: NEVec<ProximityError>) -> Self { Self::Assembly(value) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod climate;
mod comfort;
mod design;
mod epw;
mod gridded;
mod series;
mod sky;
