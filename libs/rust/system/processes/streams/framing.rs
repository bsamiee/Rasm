use core::ops::Range;
use core::{iter, mem, str};
use std::borrow::Cow;

use memchr::memmem::Finder;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub struct BytePattern(Finder<'static>);

impl BytePattern {
    #[must_use]
    pub fn new(bytes: &[u8]) -> Self { Self(Finder::new(bytes).into_owned()) }

    pub fn matches<'input>(&'input self, input: &'input [u8], mut accepts: impl FnMut(Option<u8>) -> bool) -> impl Iterator<Item = Range<usize>> {
        let mut next = 0;
        iter::from_fn(move || {
            let start = next + self.0.find(input.get(next..)?)?;
            let end = start + self.0.needle().len();
            let accepted = accepts(input.get(end).copied());
            next = start.saturating_add(1).max(accepted.then_some(end).unwrap_or_default());
            Some(accepted.then_some(start..end))
        })
        .flatten()
    }

    #[must_use]
    pub fn suffix_start(&self, input: &[u8]) -> usize {
        let needle = self.0.needle();
        (input.len().saturating_sub(needle.len())..input.len()).find(|&start| needle.starts_with(&input[start..])).unwrap_or(input.len())
    }

    #[must_use]
    pub fn replace<'chunk>(&self, replacement: &[u8], mut accepts: impl FnMut(Option<u8>) -> bool, pending: &mut Vec<u8>, chunk: &'chunk [u8], finished: bool) -> Cow<'chunk, [u8]> {
        let input = prepend(pending, Cow::Borrowed(chunk));
        let prefix_end = |from| match finished {
            true => input.len(),
            false => from + self.suffix_start(&input[from..]),
        };
        let (changed, end) = {
            let mut matches = self.matches(&input, |next| (finished || next.is_some()) && accepts(next));
            matches.next().map_or_else(
                || (None, prefix_end(0)),
                |first| {
                    let (next, mut output) = iter::once(first).chain(matches).fold((0, Vec::with_capacity(input.len())), |(next, mut output), span| {
                        output.extend_from_slice(&input[next..span.start]);
                        output.extend_from_slice(replacement);
                        (span.end, output)
                    });
                    let end = prefix_end(next);
                    output.extend_from_slice(&input[next..end]);
                    (Some(output), end)
                },
            )
        };
        pending.extend_from_slice(&input[end..]);
        changed.map_or_else(|| truncate(input, end), Cow::Owned)
    }
}

#[derive(Debug, Default)]
pub struct Utf8Chunks(Vec<u8>);

impl Utf8Chunks {
    #[must_use]
    pub const fn new() -> Self { Self(Vec::new()) }

    #[must_use]
    pub fn push<'chunk>(&mut self, bytes: Cow<'chunk, [u8]>) -> Cow<'chunk, [u8]> {
        let input = prepend(&mut self.0, bytes);
        let end = str::from_utf8(&input).err().filter(|error| error.error_len().is_none()).map_or(input.len(), |error| error.valid_up_to());
        self.0.extend_from_slice(&input[end..]);
        truncate(input, end)
    }

    #[must_use]
    pub fn finish(&mut self) -> Vec<u8> { mem::take(&mut self.0) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn prepend<'input>(pending: &mut Vec<u8>, input: Cow<'input, [u8]>) -> Cow<'input, [u8]> {
    match pending.as_slice() {
        [] => input,
        _ => {
            let mut bytes = mem::take(pending);
            bytes.extend_from_slice(&input);
            Cow::Owned(bytes)
        }
    }
}

fn truncate(input: Cow<'_, [u8]>, end: usize) -> Cow<'_, [u8]> {
    match input {
        Cow::Borrowed(bytes) => Cow::Borrowed(&bytes[..end]),
        Cow::Owned(mut bytes) => {
            bytes.truncate(end);
            Cow::Owned(bytes)
        }
    }
}
