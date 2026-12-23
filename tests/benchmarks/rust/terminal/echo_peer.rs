use std::io::{self, Write as _};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> io::Result<()> {
    let mut output = io::stdout().lock();
    io::copy(&mut io::stdin().lock(), &mut output)?;
    output.flush()
}
