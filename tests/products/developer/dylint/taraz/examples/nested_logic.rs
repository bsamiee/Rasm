use core::hint::black_box;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn deep(rows: &[u32]) -> Option<u32> {
    //~^ nested_logic nests logic 4 levels
    rows.first().and_then(|row| {
        black_box(row);
        black_box(Some(*row)).and_then(|cell| {
            black_box(cell);
            black_box(Some(cell)).and_then(|held| {
                black_box(held);
                black_box(Some(held)).map(|inner| {
                    black_box(inner);
                    inner
                })
            })
        })
    })
}

fn shallow(rows: &[u32]) -> Option<u32> {
    rows.first().and_then(|row| {
        black_box(row);
        black_box(Some(*row)).and_then(|cell| {
            black_box(cell);
            black_box(Some(cell)).map(|held| {
                black_box(held);
                held
            })
        })
    })
}

fn flat(rows: &[u32]) -> u32 { rows.iter().filter(|row| row.is_multiple_of(2)).map(|row| row.strict_add(1)).sum() }

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() { black_box((deep(&[1]), shallow(&[2]), flat(&[3]))); }
