use xxhash_rust::xxh3::Xxh3;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn digest(chunks: impl IntoIterator<Item: AsRef<[u8]>>) -> u64 {
    let mut hash = Xxh3::new();
    chunks.into_iter().for_each(|chunk| hash.update(chunk.as_ref()));
    hash.digest()
}
