use core::error::Error;
use core::hint::black_box;

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) type Outcome<T> = Result<T, Box<dyn Error>>;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

fn require(condition: bool, detail: &'static str) -> Outcome<()> { condition.then_some(()).ok_or_else(|| detail.into()) }

pub(crate) fn visit(selected: impl Fn(Domain) -> bool, mut handle: impl FnMut(&'static str, String, u64, bool, Prepared) -> Outcome<()>) -> Outcome<()> {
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
