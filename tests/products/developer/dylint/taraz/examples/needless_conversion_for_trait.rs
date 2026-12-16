use core::hint::black_box;
use std::ffi::OsStr;
use std::path::Path;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn measured<T: AsRef<OsStr>>(value: T) -> usize { value.as_ref().len() }

fn counted<I: IntoIterator>(values: I) -> usize { values.into_iter().count() }

fn kept<T: Sized>(value: T) -> T { value }

fn rooted(root: &Path) -> usize { measured(root.as_os_str()) } //~ needless_conversion_for_trait fix [".as_os_str()", ""]

fn named(name: &str) -> usize { measured(Path::new(name)) } //~ needless_conversion_for_trait a value whose input already satisfies its bounds

fn listed(values: &[u8]) -> usize { counted(values.iter()) } //~ needless_conversion_for_trait

fn held(name: &str) -> &Path { kept(Path::new(name)) }

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() { black_box(&(rooted, named, listed, held, measured::<&str>, counted::<&[u8]>, kept::<u8>)); }
