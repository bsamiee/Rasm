use core::iter;
use std::io::{self, BufRead as _, Write as _};
use std::process;

use clap::Parser;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Parser)]
#[command(about = "Debuggee of the derang suite, counting past a stated list")]
struct Arguments {
    #[arg(long, help = "Write the process id, then take one step per line of standard input until it ends")]
    paced: bool,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

fn main() -> io::Result<()> {
    let names = ["ada", "grace", "linus"];
    let Arguments { paced } = Arguments::parse();
    let mut output = io::stdout().lock();
    paced.then(|| writeln!(output, "{}", process::id())).transpose()?;
    let mut input = paced.then(|| io::stdin().lock());
    let steps = iter::repeat_with(|| input.as_mut().map(|stream| stream.skip_until(b'\n')).transpose());
    steps.take_while(|step| !matches!(step, Ok(Some(0)))).enumerate().try_for_each(|(step_index, received)| {
        received?;
        let following = step_index + names.len();
        writeln!(output, "{following}")
    })
}
