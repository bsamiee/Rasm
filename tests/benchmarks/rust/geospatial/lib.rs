#![feature(default_field_values)]

use core::cell::LazyCell;
use core::hint::black_box;

use criterion::Criterion;
use rasm_bench::must;

use crate::coordinates::{FrameBatch, Projection};
use crate::exposure::{AnnualDome, AnnualExposure};
use crate::observations::{Comfort, EpwYear, Grid};

// --- [TYPES] ----------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Regime {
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

#[derive(Debug, Clone, Copy)]
pub enum Scenario {
    Dome(Regime),
    Exposure(Regime, u32),
    Epw(Regime),
    Comfort(Regime, u32),
    Grid { regime: Regime, sites: u32, leads: u32 },
    Projection(Regime, u32),
    Frame(Regime, u32),
}

impl Scenario {
    pub fn solar() -> impl Iterator<Item = Self> {
        Regime::ALL.into_iter().flat_map(|regime| core::iter::once(Self::Dome(regime)).chain([1000, 50_000].into_iter().map(move |count| Self::Exposure(regime, count))))
    }

    pub fn weather() -> impl Iterator<Item = Self> {
        Regime::ALL.into_iter().flat_map(|regime| {
            core::iter::once(Self::Epw(regime))
                .chain([720, 8760].into_iter().map(move |count| Self::Comfort(regime, count)))
                .chain([(100, 24), (1000, 168)].into_iter().map(move |(sites, leads)| Self::Grid { regime, sites, leads }))
        })
    }

    pub fn site() -> impl Iterator<Item = Self> {
        Regime::ALL.into_iter().flat_map(|regime| [10_000, 1_000_000].into_iter().flat_map(move |count| [Self::Projection(regime, count), Self::Frame(regime, count)]))
    }

    pub fn all() -> impl Iterator<Item = Self> { Self::solar().chain(Self::weather()).chain(Self::site()) }

    #[must_use]
    pub fn name(self) -> String {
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

    pub fn prepare(self) -> Result<Workload, Failure> {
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

// --- [MODELS] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Workload(Prepared);

impl Workload {
    pub fn execute(&self) -> Result<(), Failure> {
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

    pub fn verified(&self) -> Result<u64, Failure> {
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
pub enum Failure {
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

// --- [OPERATIONS] -----------------------------------------------------------------------

pub fn timing(scenarios: impl IntoIterator<Item = Scenario>) {
    #[cfg(target_os = "macos")]
    must(rasm_bench::request_interactive_qos());
    let mut criterion = Criterion::default().sample_size(10).configure_from_args();
    for scenario in scenarios {
        let verified = LazyCell::new(|| {
            let workload = must(scenario.prepare());
            black_box(must(workload.verified()));
            workload
        });
        criterion.bench_function(&scenario.name(), |bencher| {
            let work = LazyCell::force(&verified);
            bencher.iter(|| must(work.execute()));
        });
    }
    criterion.final_summary();
}

// --- [COMPOSITION] ----------------------------------------------------------------------

mod coordinates;
mod exposure;
mod observations;
