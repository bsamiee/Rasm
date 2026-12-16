use core::hint::black_box;
use core::num::NonZero;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn batch() -> Option<NonZero<usize>> { NonZero::new(64) } //~ runtime_nonzero_literal `const { NonZero::new(64).unwrap() }`

fn single() -> Option<NonZero<u32>> { NonZero::<u32>::new(1) } //~ runtime_nonzero_literal `NonZero::<u32>::MIN`

fn signed() -> Option<NonZero<i32>> { NonZero::<i32>::new(1) } //~ runtime_nonzero_literal `const { NonZero::<i32>::new(1).unwrap() }`

fn folded() -> NonZero<usize> { const { NonZero::new(64).unwrap() } }

fn zero() -> Option<NonZero<u8>> { NonZero::new(0) }

//~v forwarding_function
fn counted(count: usize) -> Option<NonZero<usize>> { NonZero::new(count) }

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() { black_box((batch(), single(), signed(), folded(), zero(), counted(3))); }
