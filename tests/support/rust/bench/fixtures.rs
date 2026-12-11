use rand::rngs::StdRng;
use rand::{Rng as _, RngExt as _, SeedableRng as _};
use xxhash_rust::xxh3::Xxh3;

use crate::BenchError;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, PartialEq, Eq)]
pub struct SeededRng(StdRng);

impl SeededRng {
    #[must_use]
    pub fn new(seed: u64) -> Self { Self(StdRng::seed_from_u64(seed)) }

    pub fn next_u64(&mut self) -> u64 { self.0.next_u64() }

    pub fn next_f64(&mut self) -> f64 { self.0.random() }
}

impl Iterator for SeededRng {
    type Item = u64;

    fn next(&mut self) -> Option<Self::Item> { Some(self.next_u64()) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn digest_chunks(chunks: impl IntoIterator<Item = impl AsRef<[u8]>>) -> u64 {
    let mut hash = Xxh3::new();
    for chunk in chunks {
        hash.update(chunk.as_ref());
    }
    hash.digest()
}

pub fn assert_digest(expected: u64, actual: u64) -> Result<(), BenchError> { (actual == expected).then_some(()).ok_or(BenchError::DigestMismatch { expected, actual }) }
