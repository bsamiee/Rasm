use core::hint::black_box;

use rasm_bench::digest;

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) type Prepared = (u64, Option<(usize, usize)>, Box<dyn Fn()>);

// --- [MODELS] --------------------------------------------------------------------------

pub(super) struct Case {
    pub(super) name: String,
    pub(super) prepare: Box<dyn Fn() -> Prepared>,
}

impl Case {
    pub(super) fn new(name: String, prepare: impl Fn() -> Prepared + 'static) -> Self { Self { name, prepare: Box::new(prepare) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn fingerprint(values: impl IntoIterator<Item = u64>) -> u64 { digest(&values.into_iter().flat_map(u64::to_le_bytes).collect::<Vec<_>>()) }

pub(super) fn prepared<T>(checksum: u64, limits: Option<(usize, usize)>, run: impl Fn() -> T + 'static) -> Prepared { (checksum, limits, Box::new(move || drop(black_box(run())))) }

pub(super) fn matrix() -> impl Iterator<Item = Case> { dependency::cases().chain(network::cases()).chain(layout::cases()) }

// --- [COMPOSITION] ---------------------------------------------------------------------

#[path = "dependency.rs"]
mod dependency;
#[path = "layout.rs"]
mod layout;
#[path = "network.rs"]
mod network;
