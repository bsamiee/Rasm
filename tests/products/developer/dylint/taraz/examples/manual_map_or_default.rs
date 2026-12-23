use core::hint::black_box;

// --- [TYPES] ---------------------------------------------------------------------------

struct Reading(Option<u8>);

impl Reading {
    fn map_or_else<T>(&self, absent: impl FnOnce() -> T, present: impl FnOnce(u8) -> T) -> T { self.0.map_or_else(absent, present) } //~ single_reader
}

// --- [OPERATIONS] ----------------------------------------------------------------------

//~v manual_map_or_default fix ["member.map_or_else(Vec::new, |index| vec![3, index, 2])", "member.map_or_default(|index| vec![3, index, 2])"]
fn flags(member: Option<u8>) -> Vec<u8> { member.map_or_else(Vec::new, |index| vec![3, index, 2]) }

//~v manual_map_or_default fix ["Option::map_or_else(count, Default::default, |held| held.strict_mul(2))", "count.map_or_default(|held| held.strict_mul(2))"]
fn doubled(count: Option<u32>) -> u32 { Option::map_or_else(count, Default::default, |held| held.strict_mul(2)) }

fn letters(label: Option<&str>) -> usize { label.map_or_else(Vec::new, |held| held.chars().collect()).len() }

fn owned(values: Option<[u8; 2]>) -> usize { values.map_or_else(Vec::new, Into::into).len() }

fn named(member: Option<u8>) -> Vec<u8> { member.map_or_else(|| vec![8], |index| vec![index]) }

fn custom(reading: &Reading) -> Vec<u8> { reading.map_or_else(Vec::new, |value| vec![value]) }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() { black_box((flags(Some(1)), doubled(None), letters(Some("load")), owned(Some([1, 2])), named(None), custom(&Reading(Some(1))))); }
