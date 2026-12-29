#![feature(deref_patterns, float_conversions, integer_casts, iter_order_by, macro_metavar_expr, mut_restriction, nonpoison_rwlock, sync_nonpoison)]
#![cfg_attr(feature = "arrow", feature(const_trait_impl))]
#![cfg_attr(feature = "interchange", feature(convert_float_to_int, macro_metavar_expr_concat))]

// --- [MODULES] -------------------------------------------------------------------------

// --- [WORKSPACE]

pub mod formulas;
pub mod grid;
mod schema;
pub mod sync;
pub mod views;
mod workspace;

// --- [INTERCHANGE]

#[cfg(feature = "arrow")]
pub mod arrow;
#[cfg(feature = "interchange")]
pub mod cells;
#[cfg(feature = "interchange")]
pub mod delimited;
#[cfg(feature = "interchange")]
mod errors;
#[cfg(feature = "ods")]
pub mod ods;
#[cfg(any(feature = "xlsx", feature = "ods"))]
pub mod printing;
#[cfg(feature = "interchange")]
pub mod projection;
#[cfg(feature = "interchange")]
pub mod reading;
#[cfg(feature = "xlsx")]
pub mod xlsx;

// --- [EXPORTS] -------------------------------------------------------------------------

#[cfg(feature = "interchange")]
pub use errors::{RowError, WorkbooksError};
pub use schema::{CellViolation, Field, FieldId, FieldKind, FieldViolation, Link, ModelError, RecordId, Relation, Sheet, SheetId, Workbook, WorkbookId};
pub use workspace::{Changes, Content, Edit, Output, Record, Snapshot, Workspace};
