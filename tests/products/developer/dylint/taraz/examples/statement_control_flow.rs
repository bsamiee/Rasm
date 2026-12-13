use core::future::ready;
use core::hint::black_box;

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
    black_box((selected, changed, projected, mapped));
}
