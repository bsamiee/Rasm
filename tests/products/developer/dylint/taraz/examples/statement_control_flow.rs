use core::future::ready;
use core::hint::black_box;

use cavalier_contours::static_aabb2d_index::{Control, StaticAABB2DIndexBuilder};
use clap::Parser;
use tokio::sync::watch;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Parser)]
struct Arguments {
    #[arg(long, default_value_t = 2, value_parser = str::parse::<u8>)]
    steps: u8,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() {
    let Arguments { steps } = Arguments::parse();
    futures::executor::block_on(async {
        //~v statement_control_flow `for` loop runs statements
        for step in 0..steps {
            black_box(ready(step).await);
        }
    });
    let (sender, _) = watch::channel(steps);
    let mut previous = 0;
    sender.send_modify(|held| previous = core::mem::replace(held, held.saturating_add(1)));
    let mut changed = None;
    watch::Sender::send_if_modified(&sender, |held| {
        changed = Some(*held);
        false
    });
    let mut taken = None;
    watch::Sender::send_if_modified(&sender, |held| {
        taken = held.checked_add(1);
        taken.is_some()
    });
    let mut kept = None;
    watch::Sender::send_if_modified(&sender, |held| {
        kept = kept.or(held.checked_add(1)); //~ statement_control_flow `kept` is reassigned
        kept.is_some()
    });
    let mut read = None;
    watch::Sender::send_if_modified(&sender, |held| {
        black_box(read);
        read = held.checked_add(1); //~ statement_control_flow `read` is reassigned
        read.is_some()
    });
    let mut total = steps;
    sender.send_modify(|held| {
        total = total.saturating_add(*held); //~ statement_control_flow `total` is reassigned
        *held = total;
    });
    let mut projected = steps;
    let mapped = Some(steps).map(|step| {
        projected = step.saturating_add(1); //~ statement_control_flow `projected` is reassigned
        step.saturating_sub(1)
    });
    let selected;
    selected = previous.max(total);
    black_box((selected, changed, taken, kept, read, projected, mapped));

    let mut bounds = StaticAABB2DIndexBuilder::new(2);
    bounds.add(1.0_f64, 0.0, 1.0, 0.0);
    bounds.add(3.0, 0.0, 3.0, 0.0);
    let index = bounds.build().unwrap_or_else(|failure| panic!("{failure}"));
    let mut nearest = f64::INFINITY;
    let mut visited = 0_usize;
    let outcome = index.visit_neighbors(0.0, 0.0, &mut |_, squared| match squared {
        beyond if beyond > nearest => Control::Break(nearest),
        distance => {
            nearest = distance;
            visited = visited.strict_add(1); //~ statement_control_flow `visited` is reassigned
            Control::Continue
        }
    });
    black_box((outcome, visited));

    let flagged = Some(steps);
    //~v statement_control_flow `match` with an empty arm runs its other arm as a statement
    match flagged {
        Some(step) => _ = black_box(step),
        None => {}
    }
    flagged.map(|step| _ = black_box(step)); //~ statement_control_flow `map` runs a unit closure for its effect
    flagged.into_iter().for_each(|step| _ = black_box(step));
    match flagged {
        Some(0) => _ = black_box(0_u8),
        Some(step) => _ = black_box(step),
        None => {}
    }
}
