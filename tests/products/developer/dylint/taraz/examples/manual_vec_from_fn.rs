use core::hint::black_box;
use std::collections::VecDeque;

// --- [TYPES] ---------------------------------------------------------------------------

struct Token(usize);

impl FromIterator<Token> for Vec<bool> {
    fn from_iter<I: IntoIterator<Item = Token>>(values: I) -> Self { values.into_iter().map(|Token(index)| index == 0).collect() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn labels(count: usize) -> Vec<String> { (0..count).map(|index| index.to_string()).collect() } //~ manual_vec_from_fn

fn squares(count: usize) -> Vec<usize> { (0..count).map(|index| index.strict_mul(index)).collect::<Vec<_>>() } //~ manual_vec_from_fn

fn zeroes(count: usize) -> Vec<u8> { (0..count).map(|_| 0_u8).collect() }

fn narrow(count: u32) -> Vec<u32> { (0..count).map(|index| index.strict_mul(2)).collect() }

fn offset(count: usize) -> Vec<usize> { (1..count).map(|index| index.strict_mul(2)).collect() }

fn custom(count: usize) -> Vec<bool> { (0..count).map(Token).collect() }

fn queued(count: usize) -> VecDeque<usize> { (0..count).map(|index| index.strict_mul(2)).collect() }

fn shadowed(count: usize) -> Vec<usize> {
    struct Vec;
    black_box(Vec);
    //~v manual_vec_from_fn
    (0..count).map(|index| index.strict_mul(2)).collect()
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() { black_box(&(squares(3), labels(2), offset(3), zeroes(2), narrow(2), queued(2), custom(2), shadowed(2))); }
