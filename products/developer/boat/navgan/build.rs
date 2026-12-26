use std::env;
use std::io::{self, Write as _};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> io::Result<()> { (env::var_os("CARGO_CFG_TARGET_OS").is_some_and(|os| os == "linux")).then(|| writeln!(io::stdout().lock(), "cargo::rustc-link-arg-bins=-no-pie")).transpose().map(drop) }
