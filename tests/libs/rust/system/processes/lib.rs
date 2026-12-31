use std::io;

use clap::ValueEnum;
use tokio::process::Command;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, ValueEnum)]
pub enum Mode {
    Echo,
    #[cfg(unix)]
    Standard,

    #[cfg(unix)]
    Term,
    #[cfg(unix)]
    IgnoreTerm,

    #[cfg(unix)]
    Detach,
    #[cfg(unix)]
    DetachTty,
    #[cfg(unix)]
    DetachInherited,

    Leaf,
    Tree,
    Owner,

    Clean,
    WaitInput,
}

impl Mode {
    pub fn command(self, mut command: Command) -> io::Result<Command> {
        let value = self.to_possible_value().ok_or(io::ErrorKind::InvalidInput)?;
        command.arg(value.get_name());
        Ok(command)
    }
}
