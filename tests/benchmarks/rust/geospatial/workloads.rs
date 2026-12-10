use core::hint::black_box;

use coordinates::{FrameBatch, Projection};
use exposure::{AnnualDome, AnnualExposure};
use observations::{Comfort, EpwYear, Grid};

// --- [TYPES] ----------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Regime {
    Easy,
    Hard,
}

impl Regime {
    const ALL: [Self; 2] = [Self::Easy, Self::Hard];

    const fn name(self) -> &'static str {
        match self {
            Self::Easy => "easy",
            Self::Hard => "hard",
        }
    }
}

// --- [MODELS] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(crate) enum Scenario {
    Dome(Regime),
    Exposure(Regime, u32),
    Epw(Regime),
    Comfort(Regime, u32),
    Grid { regime: Regime, sites: u32, leads: u32 },
    Projection(Regime, u32),
    Frame(Regime, u32),
}

impl Scenario {
    pub(crate) fn all() -> impl Iterator<Item = Self> {
        let solar = Regime::ALL.into_iter().flat_map(|regime| core::iter::once(Self::Dome(regime)).chain([1000, 50_000].into_iter().map(move |count| Self::Exposure(regime, count))));
        let weather = Regime::ALL.into_iter().flat_map(|regime| {
            core::iter::once(Self::Epw(regime))
                .chain([720, 8760].into_iter().map(move |count| Self::Comfort(regime, count)))
                .chain([(100, 24), (1000, 168)].into_iter().map(move |(sites, leads)| Self::Grid { regime, sites, leads }))
        });
        let site = Regime::ALL.into_iter().flat_map(|regime| [10_000, 1_000_000].into_iter().flat_map(move |count| [Self::Projection(regime, count), Self::Frame(regime, count)]));
        solar.chain(weather).chain(site)
    }

    #[must_use]
    pub(crate) fn name(self) -> String {
        match self {
            Self::Dome(Regime::Easy) => "perez-annual/easy-aggregate-8760".to_owned(),
            Self::Dome(Regime::Hard) => "perez-annual/hard-hourly-refined-8760".to_owned(),
            Self::Exposure(regime, count) => format!("annual-irradiance/{}-{count}", regime.name()),
            Self::Epw(Regime::Easy) => "epw-parse/easy-sparse-8760".to_owned(),
            Self::Epw(Regime::Hard) => "epw-parse/hard-complete-8760".to_owned(),
            Self::Comfort(regime, count) => format!("utci-pmv/{}-{count}", regime.name()),
            Self::Grid { regime, sites, leads } => format!("grib-interpolation/{}-{sites}-sites-{leads}-hours", regime.name()),
            Self::Projection(regime, count) => format!("wgs84-utm/{}-{count}", regime.name()),
            Self::Frame(regime, count) => format!("local-enu/{}-{count}", regime.name()),
        }
    }

    pub(crate) fn prepare(self) -> Result<Workload, Failure> {
        Ok(Workload(match self {
            Self::Dome(regime) => Prepared::Dome(AnnualDome::new(regime)?),
            Self::Exposure(regime, count) => Prepared::Exposure(AnnualExposure::new(regime, count)?),
            Self::Epw(regime) => Prepared::Epw(EpwYear::new(regime)),
            Self::Comfort(regime, count) => Prepared::Comfort(Comfort::new(regime, count)),
            Self::Grid { regime, sites, leads } => Prepared::Grid(Grid::new(regime, sites, leads)?),
            Self::Projection(regime, count) => Prepared::Projection(Projection::new(regime, count)?),
            Self::Frame(regime, count) => Prepared::Frame(FrameBatch::new(regime, count)?),
        }))
    }
}

#[derive(Debug)]
pub(crate) struct Workload(Prepared);

impl Workload {
    pub(crate) fn execute(&self) -> Result<(), Failure> {
        match black_box(&self.0) {
            Prepared::Dome(work) => drop(black_box(work.evaluate()?)),
            Prepared::Exposure(work) => drop(black_box(work.evaluate()?)),
            Prepared::Epw(work) => drop(black_box(work.evaluate()?)),
            Prepared::Comfort(work) => drop(black_box(work.evaluate()?)),
            Prepared::Grid(work) => drop(black_box(work.evaluate()?)),
            Prepared::Projection(work) => drop(black_box(work.evaluate()?)),
            Prepared::Frame(work) => drop(black_box(work.evaluate())),
        }
        Ok(())
    }

    pub(crate) fn verified(&self) -> Result<u64, Failure> {
        match &self.0 {
            Prepared::Dome(work) => {
                let (groups, sky) = work.evaluate()?;
                work.verify(&groups, &sky)
            }
            Prepared::Exposure(work) => work.verify(&work.evaluate()?),
            Prepared::Epw(work) => work.verify(&work.evaluate()?),
            Prepared::Comfort(work) => work.verify(&work.evaluate()?),
            Prepared::Grid(work) => work.verify(&work.evaluate()?),
            Prepared::Projection(work) => {
                let (grid, returned) = work.evaluate()?;
                work.verify(&grid, &returned)
            }
            Prepared::Frame(work) => work.verify(&work.evaluate()),
        }
    }
}

#[derive(Debug)]
enum Prepared {
    Dome(AnnualDome),
    Exposure(AnnualExposure),
    Epw(EpwYear),
    Comfort(Comfort),
    Grid(Grid),
    Projection(Projection),
    Frame(FrameBatch),
}

// --- [ERRORS] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum Failure {
    #[error(transparent)]
    Bench(#[from] rasm_bench::BenchError),
    #[error(transparent)]
    Weather(#[from] rasm_weather::WeatherError),
    #[error(transparent)]
    Solar(#[from] rasm_solar_geometry::SolarError),
    #[error(transparent)]
    Site(#[from] rasm_site::SiteError),
    #[error(transparent)]
    Elevation(#[from] rasm_site::ElevationError),
    #[error(transparent)]
    Time(#[from] jiff::Error),
    #[error(transparent)]
    Integer(#[from] core::num::TryFromIntError),
    #[error(transparent)]
    Float(#[from] typed_floats::InvalidNumber),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error("benchmark assembly refused: {0}")]
    Assembly(String),
    #[error("benchmark oracle failed: {0}")]
    Oracle(&'static str),
}

// --- [COMPOSITION] ----------------------------------------------------------------------

mod coordinates;
mod exposure;
mod observations;
