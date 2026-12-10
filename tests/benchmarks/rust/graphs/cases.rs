use core::hint::black_box;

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

pub(super) fn prepared<T>(digest: u64, limit: Option<(usize, usize)>, run: impl Fn() -> T + 'static) -> Prepared { (digest, limit, Box::new(move || drop(black_box(run())))) }

pub(super) fn matrix() -> impl Iterator<Item = Case> { dependency::cases().chain(network::cases()).chain(layout::cases()) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod dependency;
mod layout;
mod network;
