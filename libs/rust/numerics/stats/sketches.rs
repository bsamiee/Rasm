use core::num::FpCategory;

use average::{Estimate as _, Merge, Variance};
use datasketches::tdigest::{TDigest, TDigestMut};
use rayon::iter::{FromParallelIterator, IntoParallelIterator, ParallelIterator as _};
use rayon::slice::ParallelSlice as _;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_core::de::Error as _;
use serde_with::{Bytes, DeserializeAs as _};

use crate::StatsError;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BATCH: usize = 1 << 14;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Default, Serialize, Deserialize, derive_more::AsRef)]
pub struct Summary {
    #[as_ref]
    moments: Variance,
    #[serde(serialize_with = "encode", deserialize_with = "decode")]
    digest: TDigestMut,
    non_finite: u64,
}

impl Summary {
    pub fn new(compression: u16) -> Result<Self, StatsError> { Ok(Self { digest: TDigestMut::new(compression)?, ..Self::default() }) }

    #[must_use]
    pub const fn non_finite(&self) -> u64 { self.non_finite }
}

impl From<Summary> for TDigest {
    fn from(value: Summary) -> Self { value.digest.freeze() }
}

impl Extend<f64> for Summary {
    fn extend<T>(&mut self, iter: T)
    where T: IntoIterator<Item = f64> {
        iter.into_iter().for_each(|value| match value.classify() {
            FpCategory::Nan | FpCategory::Infinite => self.non_finite += 1,
            FpCategory::Zero | FpCategory::Subnormal | FpCategory::Normal => {
                self.moments.add(value);
                self.digest.update(value);
            }
        });
    }
}

impl FromIterator<f64> for Summary {
    fn from_iter<T>(iter: T) -> Self
    where T: IntoIterator<Item = f64> {
        let mut summary = Self::default();
        summary.extend(iter);
        summary
    }
}

impl Merge for Summary {
    fn merge(&mut self, other: &Self) {
        self.moments.merge(&other.moments);
        self.digest.merge(&other.digest);
        self.non_finite += other.non_finite;
    }
}

impl FromIterator<Self> for Summary {
    fn from_iter<T>(iter: T) -> Self
    where T: IntoIterator<Item = Self> {
        let mut merged = Self::default();
        let digest = iter
            .into_iter()
            .map(|Self { moments, digest, non_finite }| {
                merged.merge(&Self { moments, non_finite, ..Self::default() });
                digest
            })
            .collect();
        Self { digest, ..merged }
    }
}

impl FromParallelIterator<Self> for Summary {
    fn from_par_iter<I>(par_iter: I) -> Self
    where I: IntoParallelIterator<Item = Self> {
        par_iter.into_par_iter().collect::<Vec<_>>().into_iter().collect()
    }
}

impl FromParallelIterator<f64> for Summary {
    fn from_par_iter<I>(par_iter: I) -> Self
    where I: IntoParallelIterator<Item = f64> {
        par_iter.into_par_iter().collect::<Vec<_>>().par_chunks(BATCH).map(|batch| batch.iter().copied().collect::<Self>()).collect()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn encode<S>(digest: &TDigestMut, serializer: S) -> Result<S::Ok, S::Error>
where S: Serializer {
    serializer.serialize_bytes(&digest.clone().serialize())
}

fn decode<'de, D>(deserializer: D) -> Result<TDigestMut, D::Error>
where D: Deserializer<'de> {
    Bytes::deserialize_as(deserializer).and_then(|bytes: Vec<u8>| TDigestMut::deserialize(&bytes).map_err(D::Error::custom))
}
