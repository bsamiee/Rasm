use core::future::pending;

use futures::StreamExt as _;
use rasm_processes::signals::{Signal, subscribe};
use tokio::sync::watch;

use crate::errors::EXIT_TOOL_FAILURE;
use crate::sync::{CancelProbe, CancelState};
use crate::transport::TransferError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub(crate) struct Interrupts(watch::Receiver<Option<(Signal, bool)>>);

impl Interrupts {
    pub(crate) fn install() -> Result<Self, TransferError> {
        let arrivals = subscribe([Signal::Interrupt, Signal::Terminate]).map_err(TransferError::io("handling SIGINT and SIGTERM"))?;
        let (sender, received) = watch::channel::<Option<(Signal, bool)>>(None);
        tokio::spawn(async move {
            let observe = arrivals.for_each(async |kind| {
                sender.send_modify(|seen| {
                    let repeated = seen.is_some();
                    seen.get_or_insert((kind, false)).1 = repeated;
                });
            });
            tokio::select! {
                () = sender.closed() => (),
                () = observe => (),
            }
        });
        Ok(Self(received))
    }

    pub(crate) fn exit_status(&self) -> Option<u8> { self.0.borrow().and_then(|(kind, _)| u8::try_from(kind.status()).ok()) }

    pub(crate) async fn raised(&self) -> u8 {
        let mut received = self.0.clone();
        match received.wait_for(Option::is_some).await {
            Ok(_) => self.exit_status().unwrap_or(EXIT_TOOL_FAILURE),
            Err(_) => pending().await,
        }
    }
}

impl CancelProbe for Interrupts {
    fn state(&self) -> CancelState {
        match *self.0.borrow() {
            None => CancelState::None,
            Some((_, false)) => CancelState::Soft,
            Some((_, true)) => CancelState::Hard,
        }
    }
}
