use serde::Deserialize;

use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn read<'data, T>(bytes: &'data [u8]) -> Result<T, Failure>
where T: Deserialize<'data> {
    let mut input = serde_json::Deserializer::from_slice(bytes);
    let value = serde_path_to_error::deserialize(&mut input)?;
    input.end()?;
    Ok(value)
}
