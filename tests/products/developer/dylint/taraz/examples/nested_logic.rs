use core::future::ready;
use core::hint::black_box;

use futures::{StreamExt as _, stream};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OPTION_CHAINS]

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

fn refused(rows: &[u32]) -> Option<u32> {
    //~^ nested_logic nests logic 4 levels
    rows.first().copied().and_then(|row| {
        black_box(Some(row)).and_then(|cell| {
            //~v statement_control_flow `return` exits before the tail
            let Some(held) = cell.checked_add(1) else { return black_box(Some(cell)).map(|kept| kept) };
            Some(held)
        })
    })
}

fn shallow(rows: &[u32]) -> Option<u32> {
    rows.first().and_then(|row| {
        black_box(row);
        black_box(Some(*row)).and_then(|cell| {
            black_box(cell);
            black_box(Some(cell)).and_then(|held| {
                let kept = black_box(Some(held))?;
                black_box(kept).checked_add(1)
            })
        })
    })
}

// --- [ITERATOR_CHAINS]

fn branched(rows: &[u32]) -> u32 {
    //~^ nested_logic nests logic 4 levels
    rows.iter()
        .copied()
        .map(|row| {
            black_box(Some(row)).map_or(0, |cell| {
                black_box(Some(cell)).map_or(0, |held| {
                    let doubled = held.strict_mul(2);
                    if doubled > 2 { doubled.strict_add(1) } else { doubled }
                })
            })
        })
        .sum()
}

fn flat(rows: &[u32]) -> u32 { rows.iter().filter(|row| row.is_multiple_of(2)).map(|row| row.strict_add(1)).sum() }

fn scoped(rows: &[u32]) -> u32 {
    rows.iter()
        .copied()
        .map(|row| {
            black_box(Some(row)).map_or(0, |cell| {
                black_box(Some(cell)).map_or(0, |held| {
                    let doubled = held.strict_mul(2);
                    black_box({
                        let half = doubled.strict_div(2);
                        half.strict_add(doubled)
                    })
                })
            })
        })
        .sum()
}

// --- [DISCARDED_RESULTS]

fn discarded(rows: &[u32]) { rows.iter().for_each(|row| black_box(Some(row)).into_iter().for_each(|cell| black_box(Some(cell)).into_iter().for_each(|held| _ = black_box(held)))); }

fn discarded_closure(rows: &[u32]) {
    //~^ nested_logic nests logic 4 levels
    rows.iter().for_each(|row| black_box(Some(row)).into_iter().for_each(|cell| black_box(Some(cell)).into_iter().for_each(|held| _ = black_box(held).checked_add(1).map(|sum| sum))));
}

fn looped(rows: &[u32]) {
    rows.iter().for_each(|row| {
        //~v statement_control_flow `for` loop runs statements
        for cell in 0..*row {
            black_box(Some(cell).map(|held| held));
        }
        //~v statement_control_flow `while` loop runs statements
        while black_box(false) {
            black_box(Some(row).map(|held| held));
        }
    });
}

fn looped_deep(rows: &[u32]) {
    //~^ nested_logic nests logic 4 levels
    rows.iter().for_each(|row| {
        //~v statement_control_flow `while` loop runs statements
        while black_box(false) {
            black_box(Some(row).map(|held| Some(held).map(|inner| inner)));
        }
    });
}

// --- [ASYNC_STREAMS]

async fn awaited(rows: Vec<u32>) -> Vec<u32> { stream::iter(rows).then(async |row| ready(black_box(Some(row)).map_or(0, |cell| black_box(Some(cell)).map_or(0, |held| held))).await).collect().await }

async fn awaited_block(rows: Vec<u32>) -> Vec<u32> {
    stream::iter(rows)
        .then(async |row| {
            let cell = ready(row).await;
            black_box(Some(cell)).map_or(0, |held| black_box(Some(held)).map_or(0, |inner| inner))
        })
        .collect()
        .await
}

async fn awaited_deep(rows: Vec<u32>) -> Vec<u32> {
    //~^ nested_logic nests logic 4 levels
    stream::iter(rows).then(async |row| ready(black_box(Some(row)).map_or(0, |cell| black_box(Some(cell)).map_or(0, |held| black_box(Some(held)).map_or(0, |inner| inner)))).await).collect().await
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#[tokio::main]
async fn main() {
    let rows = [1_u32, 2];
    black_box(rows.first().copied().map(|row| Some(row).map(|cell| Some(cell).map(|held| held))));
    black_box((deep(&rows), shallow(&rows), flat(&rows), scoped(&rows), branched(&rows)));
    black_box((discarded(&rows), discarded_closure(&rows), looped(&rows), looped_deep(&rows), refused(&rows)));
    black_box((awaited(rows.to_vec()).await, awaited_block(rows.to_vec()).await, awaited_deep(rows.to_vec()).await));
}
