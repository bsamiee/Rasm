use core::fmt::{self, Display};
use core::hint::black_box;

use nonempty_collections::NEVec;
use rasm_bench::must;

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) type Outcome<T> = Result<T, Failure>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Domain {
    NumericalAnalysis,
    Optimization,
    Regression,
    SignalProcessing,
    Stats,
    DynamicSimulation,
}

impl Domain {
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::NumericalAnalysis => "numerical_analysis",
            Self::Optimization => "optimization",
            Self::Regression => "regression",
            Self::SignalProcessing => "signal_processing",
            Self::Stats => "stats",
            Self::DynamicSimulation => "dynamic_simulation",
        }
    }

    fn cases(self) -> Box<dyn Iterator<Item = Case>> {
        match self {
            Self::NumericalAnalysis => Box::new(numerical_analysis::cases()),
            Self::Optimization => Box::new(optimization::cases()),
            Self::Regression => Box::new(regression::cases()),
            Self::SignalProcessing => Box::new(signal_processing::cases()),
            Self::Stats => Box::new(stats::cases()),
            Self::DynamicSimulation => Box::new(dynamic_simulation::cases()),
        }
    }
}

#[derive(Clone, Copy)]
enum Mode {
    Verify,
    Measure,
}

// --- [MODELS] --------------------------------------------------------------------------

struct Case {
    name: String,
    elements: u64,
    zero_alloc: bool,
    execute: Box<dyn FnMut(Mode) -> Outcome<u64>>,
}

impl Case {
    fn new<S, T>(name: String, elements: u64, mut state: S, mut run: impl FnMut(&mut S) -> Outcome<T> + 'static, verify: impl Fn(&S, &T) -> Outcome<u64> + 'static) -> Self
    where
        S: 'static,
        T: 'static,
    {
        Self {
            name,
            elements,
            zero_alloc: false,
            execute: Box::new(move |mode| {
                let output = black_box(run(black_box(&mut state))?);
                _ = black_box(&state);
                match mode {
                    Mode::Verify => verify(&state, &output),
                    Mode::Measure => Ok(0),
                }
            }),
        }
    }

    fn zero_alloc(self) -> Self { Self { zero_alloc: true, ..self } }
}

pub(crate) struct Prepared {
    execute: Box<dyn FnMut(Mode) -> Outcome<u64>>,
}

impl Prepared {
    pub(crate) fn verify(&mut self) -> Outcome<u64> { (self.execute)(Mode::Verify) }

    pub(crate) fn run(&mut self) -> Outcome<()> { (self.execute)(Mode::Measure).map(|_| ()) }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum Failure {
    #[error(transparent)]
    Dynamics(#[from] rasm_dynamic_simulation::DynamicsError),
    #[error("dynamic simulation failed ({} total): {}", .0.len(), .0.first())]
    DynamicsMany(NEVec<rasm_dynamic_simulation::DynamicsError>),
    #[error("numerical analysis failed ({} total): {}", .0.len(), .0.first())]
    Analysis(NEVec<rasm_numerical_analysis::AnalysisError>),
    #[error(transparent)]
    Optimize(#[from] rasm_optimization::OptimizeError),
    #[error("optimization failed ({} total): {}", .0.len(), .0.first())]
    OptimizeMany(NEVec<rasm_optimization::OptimizeError>),
    #[error("regression failed ({} total): {}", .0.len(), .0.first())]
    Regression(NEVec<rasm_regression::RegressionError>),
    #[error(transparent)]
    Spectra(#[from] rasm_signal_processing::SpectraError),
    #[error(transparent)]
    Stats(#[from] rasm_stats::StatsError),
    #[error(transparent)]
    Sketch(#[from] datasketches::error::Error),
    #[error("expected one interpolated response, got {0}")]
    UnexpectedPredictions(usize),
    #[error("missing Saltelli batch")]
    MissingSaltelliBatch,
    #[error("missing t-digest quantiles")]
    MissingQuantiles,
}

#[derive(Debug)]
struct Many<E>(NEVec<E>);

impl<E: Display> Display for Many<E> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for (index, error) in self.0.iter().enumerate() {
            if index > 0 {
                f.write_str("; ")?;
            }
            write!(f, "{error}")?;
        }
        Ok(())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn must_many<T, E>(result: Result<T, NEVec<E>>) -> T
where E: Display {
    must(result.map_err(Many))
}

pub(crate) fn visit<E>(selected: impl Fn(Domain) -> bool, mut handle: impl FnMut(&'static str, String, u64, bool, Prepared) -> Result<(), E>) -> Result<(), E> {
    for domain in [Domain::NumericalAnalysis, Domain::Optimization, Domain::Regression, Domain::SignalProcessing, Domain::Stats, Domain::DynamicSimulation] {
        if !selected(domain) {
            continue;
        }
        for Case { name, elements, zero_alloc, execute } in domain.cases() {
            handle(domain.name(), name, elements, zero_alloc, Prepared { execute })?;
        }
    }
    Ok(())
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod dynamic_simulation;
mod numerical_analysis;
mod optimization;
mod regression;
mod signal_processing;
mod stats;
