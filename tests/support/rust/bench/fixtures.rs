use xxhash_rust::xxh3::Xxh3;

use crate::BenchError;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SeededRng(u64);

impl SeededRng {
    #[must_use]
    pub const fn new(seed: u64) -> Self { Self(seed) }

    pub const fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        self.0
    }

    pub fn next_f64(&mut self) -> f64 { f64::from_bits(0x3FF0_0000_0000_0000 | (self.next_u64() >> 12)) - 1.0 }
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
