#![feature(trait_alias, type_alias_impl_trait)]

use core::fmt::Debug;
use core::hint::black_box;

// --- [TYPES] ---------------------------------------------------------------------------

type Endpoints = [u32; 2]; //~ type_alias

type Reading = Option<impl Debug>;

trait Comparable = Ord; //~ type_alias

trait Lasting = 'static; //~ type_alias

trait Snapshot = Copy + Debug;

struct Word;

impl core::ops::Add<u8> for Word {
    type Output = u8;

    fn add(self, value: u8) -> Self::Output { value.saturating_add(1) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn captured(value: impl Snapshot + Lasting) -> impl Snapshot { value }

fn compared(pair: Endpoints) -> impl Comparable { pair }

#[define_opaque(Reading)]
fn reading(sample: u32) -> Reading { Some(sample) }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let sample = 5_u32;
    let protocol = Word + 5;
    let alias = sample; //~ value_alias
    let limit = u32::MAX; //~ value_alias
    let local = protocol;
    let backing = String::from("owned");
    let moved = backing;
    let inspected = |value: &u8| *value;
    black_box((compared([1, 2]), captured(3), reading(alias), Word, inspected(&local), moved, limit));
}
