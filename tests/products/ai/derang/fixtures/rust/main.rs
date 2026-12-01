use std::io::{self, Write as _};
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
    if paced {
        writeln!(io::stdout(), "{}", process::id())?;
    }
    for value in 0_usize.. {
        if paced && io::stdin().read_line(&mut String::new())? == 0 {
            break;
        }
        let following = value + names.len();
        writeln!(io::stdout(), "{following}")?;
    }
    Ok(())
}
