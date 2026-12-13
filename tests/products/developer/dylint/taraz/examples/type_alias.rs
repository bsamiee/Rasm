#![feature(trait_alias, type_alias_impl_trait)]

use core::fmt::Debug;
use core::hint::black_box;

// --- [TYPES] ---------------------------------------------------------------------------

type Endpoints = [u32; 2]; //~ type_alias

trait Comparable = Ord; //~ type_alias

trait Snapshot = Copy + Debug;

type Reading = Option<impl Debug>;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn compared(pair: Endpoints) -> impl Comparable { pair }

fn captured(value: impl Snapshot) -> impl Snapshot { value }

#[define_opaque(Reading)]
fn reading(sample: u32) -> Reading { Some(sample) }

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() { black_box((compared([1, 2]), captured(3), reading(4))); }
