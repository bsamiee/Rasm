use rasm_processes::signals::Signal;

use crate::sync::{CancelProbe, CancelState};
use crate::transport::TransferError;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn install() -> Result<Interrupts, TransferError> { Interrupts::install([Signal::Interrupt, Signal::Terminate]).map_err(TransferError::io("handling SIGINT and SIGTERM")) }

impl CancelProbe for Interrupts {
    fn state(&self) -> CancelState {
        match self.received() {
            None => CancelState::None,
            Some((_, false)) => CancelState::Soft,
            Some((_, true)) => CancelState::Hard,
        }
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(crate) use rasm_processes::signals::Interrupts;
