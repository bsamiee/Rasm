use core::hint::black_box;

// --- [MODELS] --------------------------------------------------------------------------

struct Reading(Option<u8>);

impl Reading {
    fn map_or_else<T>(&self, absent: impl FnOnce() -> T, present: impl FnOnce(u8) -> T) -> T { self.0.map_or_else(absent, present) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

//~v manual_map_or_default fix ["member.map_or_else(Vec::new, |index| vec![3, index, 2])", "member.map_or_default(|index| vec![3, index, 2])"]
fn flags(member: Option<u8>) -> Vec<u8> { member.map_or_else(Vec::new, |index| vec![3, index, 2]) }

//~v manual_map_or_default fix ["label.map_or_else(String::new, str::to_uppercase)", "label.map_or_default(str::to_uppercase)"]
fn heading(label: Option<&str>) -> String { label.map_or_else(String::new, str::to_uppercase) }

//~v manual_map_or_default fix ["Option::map_or_else(count, Default::default, |held| held.strict_mul(2))", "count.map_or_default(|held| held.strict_mul(2))"]
fn doubled(count: Option<u32>) -> u32 { Option::map_or_else(count, Default::default, |held| held.strict_mul(2)) }

fn letters(label: Option<&str>) -> usize { label.map_or_else(Vec::new, |held| held.chars().collect()).len() }

fn owned(label: Option<&str>) -> usize { label.map_or_else(String::new, Into::into).len() }

fn named(label: Option<&str>) -> String { label.map_or_else(|| String::from("unnamed"), str::to_owned) }

fn custom(reading: &Reading) -> Vec<u8> { reading.map_or_else(Vec::new, |value| vec![value]) }

fn failed(outcome: Result<u8, u8>) -> Vec<u8> { outcome.map_or_else(|code| vec![code], |value| vec![value, value]) }

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() {
    black_box((flags(Some(1)), heading(Some("load")), doubled(None), letters(Some("load")), owned(Some("load")), named(None), custom(&Reading(Some(1))), failed(Err(1))));
}
