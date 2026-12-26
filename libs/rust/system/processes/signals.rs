use std::io;
#[cfg(windows)]
use std::os::windows::process::ExitCodeExt as _;
use std::process::{ExitCode, Termination};

use futures::stream::{self, StreamExt as _};
use futures_core::stream::BoxStream;
#[cfg(unix)]
use tokio::signal::unix::{SignalKind, signal};
#[cfg(windows)]
use tokio::signal::windows::{ctrl_break, ctrl_c, ctrl_close, ctrl_logoff, ctrl_shutdown};
#[cfg(windows)]
use windows::Win32::Foundation::STATUS_CONTROL_C_EXIT;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq, derive_more::Display, strum::VariantArray)]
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
            unix => u8::try_from(self.status()).map_or(ExitCode::FAILURE, ExitCode::from),
            windows => ExitCode::from_raw(self.status().cast_unsigned()),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn subscribe(signals: impl IntoIterator<Item = Signal>) -> io::Result<BoxStream<'static, Signal>> {
    signals.into_iter().map(Signal::arrivals).collect::<Result<stream::SelectAll<_>, _>>().map(StreamExt::boxed)
}
