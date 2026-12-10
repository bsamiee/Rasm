use core::fmt::Display;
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
    pub(crate) const fn label(self) -> &'static str {
        match self {
            Self::Compact => "compact",
            Self::Complex => "complex",
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy, Debug)]
pub(crate) struct Scenario {
    group: &'static str,
    sizes: [u32; 2],
    prepare: fn(u32, Regime) -> Prepared,
}

pub(crate) struct Case {
    pub(crate) name: String,
    pub(crate) prepare: Box<dyn Fn() -> Prepared>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn must_many<T, E>(result: Result<T, NEVec<E>>) -> T
where E: Display {
    must(result.map_err(|errors| errors.iter().map(ToString::to_string).collect::<Vec<_>>().join("; ")))
}

fn prepared<T: 'static>(run: impl Fn() -> T + 'static, verify: impl FnOnce(&T) -> u64) -> Prepared {
    let digest = verify(&run());
    (digest, Box::new(move || drop(black_box(run()))))
}

pub(crate) fn cases() -> impl Iterator<Item = Case> {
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

const SCENARIOS: [Scenario; 6] = [
    Scenario { group: "ifcx/parse", sizes: [1_000, 100_000], prepare: ifcx::parse },
    Scenario { group: "ifcx/spatial", sizes: [1_000, 100_000], prepare: ifcx::spatial },
    Scenario { group: "ifcx/incremental-edit", sizes: [1_000, 100_000], prepare: ifcx::edit },
    Scenario { group: "dwg/binary-decode", sizes: [500, 25_000], prepare: dwg::parse },
    Scenario { group: "dwg/block-layout-expansion", sizes: [500, 25_000], prepare: dwg::expand },
    Scenario { group: "bcf/archive-camera-clipping", sizes: [10, 500], prepare: bcf::parse },
];
