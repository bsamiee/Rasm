use core::ops::ControlFlow;
use core::pin::Pin;
use core::str;
use core::task::{Poll, ready};
use std::error::Report;
use std::io;

use bstr::ByteSlice as _;
use futures::{StreamExt as _, stream};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use tokio::io::{AsyncBufRead as _, AsyncRead, BufReader};

// --- [MODULES] -------------------------------------------------------------------------

mod framing;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub async fn lines(input: impl AsyncRead + Unpin, limit: u64, mut each: impl FnMut(&str)) {
    _ = visit_lines(input, limit, |line| {
        each(line);
        ControlFlow::<()>::Continue(())
    })
    .await
    .unwrap_or_else(|error| {
        tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(&error), "process output unreadable");
        None
    });
}

pub async fn visit_lines<B>(input: impl AsyncRead + Unpin, limit: u64, mut each: impl FnMut(&str) -> ControlFlow<B>) -> io::Result<Option<B>> {
    let budget = limit.saturating_cast::<usize>();
    let kept = budget.checked_sub(1).map_or(0, |last| last.saturating_add(char::MAX_LEN_UTF8));
    let (mut reader, mut carried, mut lossy) = (BufReader::new(input), Vec::new(), String::new());
    let mut emit = |line: &[u8]| match line {
        [] => ControlFlow::Continue(()),
        _ => {
            let bytes = line.strip_suffix(b"\n").map_or(line, |text| text.strip_suffix(b"\r").unwrap_or(text));
            let text = match str::from_utf8(bytes) {
                Ok(text) => text,
                Err(_) => {
                    lossy.clear();
                    bytes.to_str_lossy_into(&mut lossy);
                    &lossy
                }
            };
            each(text.split_at(text.floor_char_boundary(budget)).0)
        }
    };

    stream::poll_fn(|context| match ready!(Pin::new(&mut reader).poll_fill_buf(context)) {
        Err(source) => Poll::Ready(Some(Err(source))),
        Ok([]) => Poll::Ready(emit(&carried).break_value().map(|value| Ok(Some(value)))),
        Ok(chunk) => {
            let result = scan_chunk(chunk, kept, &mut carried, &mut emit);
            let count = chunk.len();
            Pin::new(&mut reader).consume(count);
            Poll::Ready(Some(Ok(result.break_value())))
        }
    })
    .filter_map(|line| core::future::ready(line.transpose()))
    .next()
    .await
    .transpose()
}

fn scan_chunk<B>(chunk: &[u8], kept: usize, carried: &mut Vec<u8>, mut emit: impl FnMut(&[u8]) -> ControlFlow<B>) -> ControlFlow<B> {
    chunk.lines_with_terminator().try_for_each(|part| {
        let bounded = &part[..part.len().min(kept.saturating_sub(carried.len()))];
        match part {
            [.., b'\n'] if carried.is_empty() => emit(bounded),
            [.., b'\n'] => {
                carried.extend_from_slice(bounded);
                let result = emit(carried);
                carried.clear();
                result
            }
            _ => {
                carried.extend_from_slice(bounded);
                ControlFlow::Continue(())
            }
        }
    })
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use framing::{BytePattern, Utf8Chunks};
