use core::panic::Location;
use std::backtrace::Backtrace;
use std::panic::PanicHookInfo;

use opentelemetry_semantic_conventions::attribute::{CODE_COLUMN_NUMBER, CODE_FILE_PATH, CODE_LINE_NUMBER, EXCEPTION_MESSAGE, EXCEPTION_STACKTRACE};

pub const PANIC: &str = "panic";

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
