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
    paced.then(|| writeln!(io::stdout(), "{}", process::id())).transpose()?;
    let mut input = paced.then(|| io::stdin().lock().lines());
    iter::from_fn(|| input.as_mut().map_or(Some(Ok(())), |lines| lines.next().map(|line| line.map(drop)))).enumerate().try_for_each(|(value, received)| {
        received?;
        let following = value + names.len();
        writeln!(io::stdout(), "{following}")
    })
}
