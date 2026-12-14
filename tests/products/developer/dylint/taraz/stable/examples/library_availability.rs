#![feature(type_changing_struct_update)]

use core::fmt::Debug;
use core::hint::black_box;
use std::collections::VecDeque;
use std::path::Path;

// --- [CONTRACTS] -----------------------------------------------------------------------

trait Sink: Debug {
    fn diagnostic(&self) -> &dyn Debug;
}

impl Sink for u8 {
    fn diagnostic(&self) -> &dyn Debug { self }
}

// --- [MODELS] --------------------------------------------------------------------------

struct Transfer<State> {
    state: State,
    code: u8,
    message: String,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() {
    let outputs: [Option<u16>; 2] = [None, Some(128)];
    black_box(outputs);

    let path = Path::new(black_box("older.rs"));
    black_box(path.as_os_str().is_empty());

    let octets = black_box(vec![0x66, 0x6F, 0xFF]);
    black_box(String::from_utf8_lossy(&octets).into_owned());

    let mut recent = VecDeque::from(black_box([13_u8, 21, 34]));
    let kept = black_box(2);
    recent.drain(..recent.len().saturating_sub(kept));
    black_box(recent);

    let record = black_box([0_u8, 1, 2, 3]);
    let octets = black_box(&record[..]);
    let complete: Option<&[u8; 4]> = octets.try_into().ok();
    let prefix: Option<[u8; 2]> = record[..2].try_into().ok(); //~ manual_slice_as_array `<[_]>::first_chunk::<2>(&record).copied()`
    black_box((complete, prefix));

    let indices = (0..black_box(3_usize)).map(|index| index.saturating_mul(index)).collect::<Vec<_>>();
    let joined = black_box([5_u8, 8]).into_iter().chain([13, 21]);
    let weights = black_box([1_u8, 2]);
    let paired = weights.iter().zip(&record); //~ explicit_iter_chain_zip call `iter::zip`
    black_box((indices, joined.count(), paired.count()));

    let log: &dyn Sink = black_box(&2_u8);
    black_box(log.diagnostic());

    let transfer = Transfer { state: (), code: 3, message: String::from("payload") };
    let received = Transfer { state: black_box(5_u32), code: transfer.code, message: transfer.message }; //~ manual_type_changing_struct_update write the changed fields
    let reset = Transfer { state: (), ..received };
    black_box((received.state, reset.code, reset.message));
}
