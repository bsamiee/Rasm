#![feature(deref_patterns, macro_metavar_expr)]

// --- [MODULES] -------------------------------------------------------------------------

mod application;
mod arrow;
mod delimited;
mod editing;
mod errors;
mod evaluation;
mod fixtures;
mod formulas;
mod grid;
mod live;
mod ods;
mod outputs;
mod pivot;
mod preservation;
mod printing;
mod projection;
mod reading;
mod recalculation;
mod register;
mod relations;
mod roundtrip;
mod sequences;
mod stream;
mod sync;
mod tables;
mod transactions;
mod traversal;
mod values;
mod views;
mod writing;

// --- [FIXTURES] ------------------------------------------------------------------------

macro_rules! ids {
    ($kind:ident, $first:literal, $($name:ident),+) => {
        $(const $name: $kind = $kind(uuid::Uuid::from_u128($first + ${index()}));)+
    };
}

pub(crate) use ids;
