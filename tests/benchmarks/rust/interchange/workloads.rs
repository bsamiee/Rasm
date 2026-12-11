use core::fmt::{self, Display};
use core::hint::black_box;

use nonempty_collections::NEVec;
use rasm_bench::must;

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) type Prepared = (u64, Box<dyn Fn()>);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Regime {
    Compact,
    Complex,
}

impl Regime {
    const fn label(self) -> &'static str {
        match self {
            Self::Compact => "compact",
            Self::Complex => "complex",
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy, Debug)]
struct Scenario {
    group: &'static str,
    sizes: [u32; 2],
    prepare: fn(u32, Regime) -> Prepared,
}

pub(crate) struct Case {
    pub(crate) name: String,
    pub(crate) prepare: Box<dyn Fn() -> Prepared>,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(crate) enum Failure {
    #[error("unexpected camera projection for view {0}")]
    UnexpectedProjection(u32),
    #[error("spline control points mismatch")]
    SplineControlPoints,
    #[error("unexpected source entity")]
    UnexpectedSourceEntity,
    #[error("unexpected paper-space entity")]
    UnexpectedPaperEntity,
    #[error("unexpanded insert")]
    UnexpandedInsert,
    #[error("expected projected stroke")]
    ExpectedStroke,
    #[error("missing paper border")]
    MissingPaperBorder,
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

fn prepared<T>(run: impl Fn() -> T + 'static, verify: impl FnOnce(&T) -> u64) -> Prepared
where T: 'static {
    let digest = verify(&run());
    (digest, Box::new(move || drop(black_box(run()))))
}

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    const SCENARIOS: [Scenario; 6] = [
        Scenario { group: "ifcx/parse", sizes: [1_000, 100_000], prepare: ifcx::parse },
        Scenario { group: "ifcx/spatial", sizes: [1_000, 100_000], prepare: ifcx::spatial },
        Scenario { group: "ifcx/incremental-edit", sizes: [1_000, 100_000], prepare: ifcx::edit },
        Scenario { group: "dwg/binary-decode", sizes: [500, 25_000], prepare: dwg::parse },
        Scenario { group: "dwg/block-layout-expansion", sizes: [500, 25_000], prepare: dwg::expand },
        Scenario { group: "bcf/archive-camera-clipping", sizes: [10, 500], prepare: bcf::parse },
    ];
    SCENARIOS.into_iter().flat_map(|scenario| {
        scenario.sizes.into_iter().flat_map(move |size| {
            [Regime::Compact, Regime::Complex].map(|regime| Case { name: format!("{}/{}/{size}", scenario.group, regime.label()), prepare: Box::new(move || (scenario.prepare)(size, regime)) })
        })
    })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod bcf;
mod dwg;
mod ifcx;
