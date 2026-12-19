use serde_core::Deserialize;
use serde_json::Deserializer;
use xxhash_rust::xxh3::Xxh3;

use crate::Refused;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn decoded<'de, T>(json: &'de [u8], fact: &'static str) -> Result<T, Refused>
where T: Deserialize<'de> {
    let mut input = Deserializer::from_slice(json);
    let decoded = serde_path_to_error::deserialize(&mut input).map_err(|error| Refused::Output { fact, path: error.path().clone(), source: error.into_inner() })?;
    input.end().map_err(|source| Refused::Output { fact, path: serde_path_to_error::Track::new().path(), source }).map(|()| decoded)
}

#[must_use]
pub fn digest(chunks: impl IntoIterator<Item: AsRef<[u8]>>) -> u64 {
    let mut hash = Xxh3::new();
    chunks.into_iter().for_each(|chunk| hash.update(chunk.as_ref()));
    hash.digest()
}
