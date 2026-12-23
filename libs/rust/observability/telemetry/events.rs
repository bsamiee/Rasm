use core::panic::Location;
use std::backtrace::Backtrace;
use std::panic::PanicHookInfo;
#[cfg(feature = "process")]
use std::{panic, sync::Arc};

use opentelemetry_semantic_conventions::attribute::{CODE_COLUMN_NUMBER, CODE_FILE_PATH, CODE_LINE_NUMBER, EXCEPTION_MESSAGE, EXCEPTION_STACKTRACE};

// --- [VALUES] --------------------------------------------------------------------------

pub const PANIC: &str = "panic";

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn panicked(info: &PanicHookInfo<'_>) {
    let location = info.location();
    tracing::error!(
        name: PANIC,
        {
            { EXCEPTION_MESSAGE } = info.payload_as_str(),
            { EXCEPTION_STACKTRACE } = %Backtrace::force_capture(),
            { CODE_FILE_PATH } = location.map(Location::file),
            { CODE_LINE_NUMBER } = location.map(Location::line),
            { CODE_COLUMN_NUMBER } = location.map(Location::column),
        },
        "panicked"
    );
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#[cfg(feature = "process")]
pub(super) fn record_panics(flush: impl Fn() + Send + Sync + 'static) -> impl Drop {
    let active = Arc::new(flush);
    let scoped = Arc::downgrade(&active);
    panic::update_hook(move |previous, info| {
        scoped.upgrade().into_iter().for_each(|drain| {
            panicked(info);
            drain();
        });
        previous(info);
    });
    active
}
