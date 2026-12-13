use serde_core::Deserialize;
use serde_json::Deserializer;

use crate::{Refuse as _, Refused};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn decoded<'de, T>(json: &'de [u8], fact: &'static str) -> Result<T, Refused>
where T: Deserialize<'de> {
    serde_path_to_error::deserialize(&mut Deserializer::from_slice(json)).or_refuse(fact)
}
