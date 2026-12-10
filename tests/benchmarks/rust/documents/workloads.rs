use core::error::Error;

// --- [TYPES] --------------------------------------------------------------------------

pub(crate) type Result<T> = core::result::Result<T, Box<dyn Error>>;

pub(crate) trait Runner {
    fn case<I, O>(&mut self, group: &str, regime: &str, elements: u64, prepare: impl Fn() -> I, run: impl Fn(I) -> O, verify: impl Fn(&O) -> u64);
}
