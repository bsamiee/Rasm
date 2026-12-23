#![cfg_attr(dylint_lib = "taraz", allow(discarded_error, reason = "these lints fire incidentally here and are exercised by their own fixtures"))]

use core::future::ready;
use core::hint::black_box;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn drained(values: &mut Vec<u32>) -> usize {
    let _ = values.pop(); //~ let_discard fix ["let _ = ", "_ = "]
    let _: Option<u32> = values.pop(); //~ let_discard suggest ["let _: Option<u32> = ", "_ = "]
    _ = values.pop();
    #[expect(let_underscore_drop, reason = "rustc owns values with a destructor, which LET_DISCARD leaves alone")]
    let _ = String::from("held");
    let _ = values.clear();
    let _ = ready(1_u32);
    let _ = "7".parse::<u32>();
    values.len()
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() { black_box(drained(&mut vec![1, 2, 3])); }
