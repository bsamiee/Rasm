use std::env;
use std::io::{self, Write as _};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> io::Result<()> { (env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux")).then(|| writeln!(io::stdout().lock(), "cargo::rustc-link-arg-bins=-no-pie")).transpose().map(drop) }
