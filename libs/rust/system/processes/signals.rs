use core::future::{pending, ready};
use std::collections::HashSet;
use std::io;
#[cfg(windows)]
use std::os::windows::process::ExitCodeExt as _;
use std::process::{ExitCode, Termination};

use futures::stream::{self, StreamExt};
use futures_core::stream::BoxStream;
#[cfg(unix)]
use tokio::signal::unix::{SignalKind, signal};
#[cfg(windows)]
use tokio::signal::windows::{ctrl_break, ctrl_c, ctrl_close, ctrl_logoff, ctrl_shutdown};
use tokio::sync::watch;
use tokio::task::JoinHandle;
#[cfg(windows)]
use windows::Win32::Foundation::STATUS_CONTROL_C_EXIT;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, derive_more::Display, strum::VariantArray)]
#[display(rename_all = "lowercase")]
pub enum Signal {
    Interrupt,
    #[cfg(unix)]
    Terminate,
    #[cfg(unix)]
    Hangup,
    #[cfg(windows)]
    Break,
    #[cfg(windows)]
    Close,
    #[cfg(windows)]
    Logoff,
    #[cfg(windows)]
    Shutdown,
}

impl Signal {
    #[must_use]
    pub const fn status(self) -> i32 {
        cfg_select! {
            unix => 128 + self.kind().as_raw_value(),
            windows => match self {
                Self::Interrupt | Self::Break | Self::Close | Self::Logoff | Self::Shutdown => STATUS_CONTROL_C_EXIT.0,
            },
        }
    }

    #[cfg(unix)]
    const fn exit_status(self) -> u8 { self.status().saturating_cast() }

    #[cfg(unix)]
    const fn kind(self) -> SignalKind {
        match self {
            Self::Interrupt => SignalKind::interrupt(),
            Self::Terminate => SignalKind::terminate(),
            Self::Hangup => SignalKind::hangup(),
        }
    }

    fn arrivals(self) -> io::Result<BoxStream<'static, Self>> {
        macro_rules! receive {
            ($register:expr) => {{
                let mut incoming = $register?;
                Ok(stream::poll_fn(move |context| incoming.poll_recv(context)).map(move |()| self).boxed())
            }};
        }
        cfg_select! {
            unix => receive!(signal(self.kind())),
            windows => match self {
                Self::Interrupt => receive!(ctrl_c()),
                Self::Break => receive!(ctrl_break()),
                Self::Close => receive!(ctrl_close()),
                Self::Logoff => receive!(ctrl_logoff()),
                Self::Shutdown => receive!(ctrl_shutdown()),
            },
        }
    }
}

impl Termination for Signal {
    fn report(self) -> ExitCode {
        cfg_select! {
            unix => ExitCode::from(self.exit_status()),
            windows => ExitCode::from_raw(self.status().cast_unsigned()),
        }
    }
}

#[derive(Debug)]
pub struct Interrupts {
    received: watch::Receiver<Option<(Signal, bool)>>,
    listener: JoinHandle<()>,
}

impl Interrupts {
    pub fn install(signals: impl IntoIterator<Item = Signal>) -> io::Result<Self> {
        let arrivals = subscribe(signals)?;
        let (sender, received) = watch::channel::<Option<(Signal, bool)>>(None);
        let listener = tokio::spawn(arrivals.take(2).for_each(move |signal| {
            sender.send_modify(|seen| *seen = Some(seen.map_or((signal, false), |(first, _)| (first, true))));
            ready(())
        }));
        Ok(Self { received, listener })
    }

    #[must_use]
    pub fn received(&self) -> Option<(Signal, bool)> { *self.received.borrow() }

    #[cfg(unix)]
    #[must_use]
    pub fn exit_status(&self) -> Option<u8> { self.received().map(|(first, _)| first.exit_status()) }

    pub async fn raised(&self) -> Signal {
        let mut received = self.received.clone();
        let first = match received.wait_for(Option::is_some).await {
            Ok(seen) => *seen,
            Err(watch::error::RecvError { .. }) => None,
        };
        match first {
            Some((signal, _)) => signal,
            None => pending().await,
        }
    }

    #[cfg(unix)]
    pub async fn raised_status(&self) -> u8 { self.raised().await.exit_status() }
}

impl Drop for Interrupts {
    fn drop(&mut self) { self.listener.abort(); }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn subscribe(signals: impl IntoIterator<Item = Signal>) -> io::Result<BoxStream<'static, Signal>> {
    let mut subscribed = HashSet::new();
    signals.into_iter().filter(|&signal| subscribed.insert(signal)).map(Signal::arrivals).collect::<Result<stream::SelectAll<_>, _>>().map(StreamExt::boxed)
}
