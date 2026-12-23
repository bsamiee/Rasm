#![feature(inherent_associated_types)]
#![allow(incomplete_features, reason = "the fixture exercises a nightly inherent associated type")]

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Record {
    pub fields: Map<String, Value>,
    count: Number,
}

impl Record {
    pub type Ordinal = u32; //~ type_alias
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub const fn counted(record: &Record) -> &Number { &record.count }

#[must_use]
pub fn identified(id: Uuid) -> NEVec<Uuid> { nev![id] }

// --- [EXPORTS] -------------------------------------------------------------------------

pub use Record as Reading; //~ needless_import_rename
pub use itertools; //~ reexported_dependency
pub use nonempty_collections::{NEVec, nev}; //~ reexported_dependency
pub use serde_json::{Map, Number, Value};
pub use tokio::sync::watch::*; //~ reexported_dependency
pub use tokio::task::yield_now; //~ reexported_dependency
pub use uuid::{Uuid, Uuid as RecordId}; //~ needless_import_rename
