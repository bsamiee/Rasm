#![feature(allocator_ext, btreemap_alloc)]
#![cfg_attr(dylint_lib = "taraz", allow(forwarding_function, statement_control_flow, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::hint::black_box;
use std::alloc::System;
use std::cell::Cell;
use std::collections::hash_map::DefaultHasher;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::ffi::OsString;
use std::hash::BuildHasher;
use std::path::PathBuf;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, PartialEq, Eq)]
struct CopyDefault;

impl Default for CopyDefault {
    fn default() -> Self {
        eprintln!("constructing the default");
        Self
    }
}

impl PartialEq<CopyDefault> for u32 {
    fn eq(&self, _: &CopyDefault) -> bool { self.is_multiple_of(2) }
}

struct HashBuilder;

impl Default for HashBuilder {
    fn default() -> Self {
        eprintln!("constructing the hasher");
        Self
    }
}

impl BuildHasher for HashBuilder {
    type Hasher = DefaultHasher;

    fn build_hasher(&self) -> Self::Hasher { DefaultHasher::new() }
}

struct Labeled {
    name: String,
    rank: u32,
}

struct Tracked<'a>(&'a Cell<usize>);

impl Drop for Tracked<'_> {
    fn drop(&mut self) { self.0.set(self.0.get() + 1); }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCALARS]

fn captured(value: Option<u32>) -> bool {
    let count = value.unwrap_or_default();
    black_box(&|| count.saturating_add(1));
    count == 0
}

fn changed(value: Option<u32>) -> bool {
    let mut count = value.unwrap_or_default();
    count = count.saturating_add(1);
    count == 0
}

fn compared_default(value: Option<u32>) -> bool { value.unwrap_or_default() == CopyDefault::default() }

fn counted(value: Option<u32>) -> u32 { value.unwrap_or_default() }

fn counted_zero(value: Option<u32>) -> &'static str {
    let count = value.unwrap_or(0);
    if count == 0 { "none" } else { "some" }
}

fn custom_default(value: Option<CopyDefault>) -> bool { value.unwrap_or_default() == CopyDefault::default() }

fn enabled(value: Option<bool>, authorized: bool) -> bool { value.unwrap_or_default() && authorized } //~ sentinel_default

fn flagged(value: Option<bool>) -> bool { value.unwrap_or_default() }

fn initial(value: Option<char>) -> char { value.unwrap_or_default() }

fn lazy(value: Option<u32>) -> bool { value.unwrap_or_else(u32::default) != 0 } //~ sentinel_default

fn mapped_default_test(value: Option<u32>) -> bool { value.map_or_default(|value| value.saturating_mul(2)) == 0 } //~ sentinel_default

fn mapped_test(value: Option<u32>) -> bool { value.map_or(0, |value| value.saturating_mul(2)) == 0 } //~ sentinel_default

fn matched(value: Option<char>) -> bool {
    //~v sentinel_default
    match value.unwrap_or_default() {
        '\0' => false,
        _ => true,
    }
}

fn numeric(value: Option<u32>) -> bool { value.unwrap_or_default() == 0 } //~ sentinel_default

fn qualified(value: Option<u32>) -> bool { Option::unwrap_or(value, 0) != 0 } //~ sentinel_default

// --- [COLLECTIONS]

fn allocated(value: Option<BTreeMap<u32, u32, System>>) -> bool { value.unwrap_or(BTreeMap::new_in(System)).is_empty() }

fn allocated_set(value: Option<BTreeSet<u32, System>>) -> bool { value.unwrap_or(BTreeSet::new_in(System)).is_empty() }

fn borrowed(value: Option<&[u8]>) -> bool { value.unwrap_or_default().is_empty() } //~ sentinel_default

fn destruction(value: Option<Vec<Tracked<'_>>>, drops: &Cell<usize>) -> (bool, usize) { black_box((value.unwrap_or_default().is_empty(), drops.get())) }

fn hashed(value: Option<HashMap<u32, u32, HashBuilder>>) -> bool { value.unwrap_or_default().is_empty() }

fn hashed_set(value: Option<HashSet<u32, HashBuilder>>) -> bool { value.unwrap_or_default().is_empty() }

fn listed(value: Option<Vec<u32>>) -> Vec<u32> { value.unwrap_or_default() }

fn listed_empty(value: Option<Vec<u32>>) -> bool { value.unwrap_or_default().is_empty() }

fn map_empty(value: Option<BTreeMap<u32, u32>>) -> bool { value.unwrap_or_default().is_empty() }

fn mapped(value: Option<BTreeMap<u32, u32>>) -> BTreeMap<u32, u32> { value.unwrap_or_default() }

fn pending(responses: Option<Vec<u32>>) -> u32 { responses.unwrap_or_default().iter().sum() }

fn set_empty(value: Option<BTreeSet<u32>>) -> bool { value.unwrap_or_default().is_empty() }

fn sliced(value: Option<&[u8]>) -> &[u8] { value.unwrap_or_default() }

// --- [TEXT]

macro_rules! tested {
    ($value:expr) => {
        //~vv empty_string_default
        //~v empty_string_default
        $value.unwrap_or("") == ""
    };
}

fn absent(value: Option<&str>) -> bool { Option::unwrap_or_default(value).is_empty() } //~ empty_string_default

fn both(left: Option<&str>, right: Option<&str>) -> bool { tested!(left) && tested!(right) }

fn cloned(map: &BTreeMap<u32, String>, key: u32) -> String { map.get(&key).cloned().unwrap_or_default() } //~ empty_string_default

fn labeled(value: Option<String>) -> Labeled { Labeled { name: value.unwrap_or_default(), rank: 1 } } //~ empty_string_default

fn located(value: Option<PathBuf>) -> PathBuf { value.unwrap_or_default() } //~ empty_string_default

fn named(value: Option<OsString>) -> OsString { value.unwrap_or_default() } //~ empty_string_default

fn prefixed(value: Option<&str>) -> String { suffixed(String::from("a"), value.unwrap_or_default()) } //~ empty_string_default

fn suffixed(mut text: String, suffix: &str) -> String {
    text.push_str(suffix);
    text
}

fn pushed(mut text: String, value: Option<&str>) -> String {
    text.push_str(value.unwrap_or_default()); //~ empty_string_default
    text
}

fn rendered(value: Option<&str>) -> String { format!("[{}]", value.unwrap_or_default()) } //~ empty_string_default

fn spanned(value: Option<&str>) -> core::ops::Range<&str> { core::ops::Range { start: value.unwrap_or_default(), end: "z" } } //~ empty_string_default

fn textual(value: Option<&str>) -> bool { value.unwrap_or("").is_empty() } //~ empty_string_default

fn valued(value: Option<String>) -> serde_json::Value { serde_json::Value::String(value.unwrap_or_default()) }

fn viewed(value: Option<&String>) -> &str { value.map(String::as_str).unwrap_or_default() } //~ empty_string_default

// --- [CURSORS]

macro_rules! offset {
    ($cursor:expr, $rows:expr) => {
        $cursor.map_or(0, |cursor: u32| $rows.partition_point(|&row| row < cursor))
    };
}

fn next(rows: &BTreeMap<u32, String>) -> u32 { rows.last_key_value().map_or(0, |(row, _)| row.saturating_add(1)) }

fn paged(cursor: Option<u32>, rows: &[u32]) -> usize { offset!(cursor, rows) }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let names = BTreeMap::from([(1, String::from("a"))]);
    black_box(&(viewed(None).len(), cloned(&names, 1), counted(None), flagged(None), initial(None), listed(None), mapped(None), located(None), named(None), sliced(None), labeled(None).rank));
    black_box(&(paged(None, &[1]), pending(None), next(&names), counted_zero(None), listed_empty(None), both(None, Some("a")), changed(None), captured(None), prefixed(None), labeled(None).name));
    black_box((hashed(None), hashed_set(None), allocated(None), allocated_set(None), map_empty(None), set_empty(None), suffixed(String::new(), "b"), pushed(String::new(), None), valued(None)));
    black_box((numeric(None), textual(None), borrowed(None), mapped_test(None), mapped_default_test(None), matched(None), custom_default(None), compared_default(None), spanned(None), rendered(None)));
    black_box((qualified(None), absent(None), lazy(None), enabled(None, false)));
    let drops = Cell::new(0);
    black_box(destruction(Some(vec![Tracked(&drops)]), &drops));
}
