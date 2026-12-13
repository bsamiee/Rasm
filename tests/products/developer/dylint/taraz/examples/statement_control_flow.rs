use core::future::ready;
use core::hint::black_box;

use clap::Parser;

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
}
