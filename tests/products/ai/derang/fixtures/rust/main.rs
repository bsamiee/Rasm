use core::iter;
use std::io::{self, BufRead as _, Write as _};
use std::process;

use clap::Parser;
use either::Either;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(about = "Debuggee of the derang suite, counting past a stated list")]
struct Arguments {
    #[arg(long, help = "Write the process id, then take one step per line of standard input until it ends")]
    paced: bool,
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> io::Result<()> {
    let names = ["ada", "grace", "linus"];
    let Arguments { paced } = Arguments::parse();
    let mut output = io::stdout().lock();
    let steps = match paced.then(|| io::stdin().lock()) {
        Some(mut input) => {
            writeln!(output, "{}", process::id())?;
            Either::Left(iter::from_fn(move || match input.skip_until(b'\n') {
                Ok(0) => None,
                read => Some(read.map(drop)),
            }))
        }
        None => Either::Right(iter::repeat_with(|| Ok(()))),
    };
    steps.enumerate().try_for_each(|(step_index, received)| {
        received?;
        let following = step_index + names.len();
        writeln!(output, "{following}")
    })
}
