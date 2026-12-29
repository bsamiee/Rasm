use core::ops::Range;
use core::{iter, mem, str};
use std::borrow::Cow;

use bstr::Finder;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub struct BytePattern(Finder<'static>);

impl BytePattern {
    #[must_use]
    pub fn new(bytes: &[u8]) -> Self { Self(Finder::new(bytes).into_owned()) }

    pub fn matches<'input>(&'input self, input: &'input [u8], mut accepts: impl FnMut(Option<u8>) -> bool) -> impl Iterator<Item = Range<usize>> {
        iter::repeat(())
            .scan(0, move |next, ()| {
                let start = *next + self.0.find(input.get(*next..)?)?;
                let end = start + self.0.needle().len();
                let accepted = accepts(input.get(end).copied()).then_some(start..end);
                *next = accepted.as_ref().map_or(start + 1, |span| span.end.max(start + 1));
                Some(accepted)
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
        let mut next = 0;
        let mut output = None;
        self.matches(&input, |following| (finished || following.is_some()) && accepts(following)).for_each(|span| {
            let bytes = output.get_or_insert_with(|| Vec::with_capacity(input.len()));
            bytes.extend_from_slice(&input[mem::replace(&mut next, span.end)..span.start]);
            bytes.extend_from_slice(replacement);
        });
        let end = (!finished).then(|| &input[next..]).map_or(input.len(), |tail| next + self.suffix_start(tail));
        pending.extend_from_slice(&input[end..]);
        match output {
            None => truncate(input, end),
            Some(mut output) => {
                output.extend_from_slice(&input[next..end]);
                Cow::Owned(output)
            }
        }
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
        let (last, width) = bstr::decode_last_utf8(&input);
        let start = input.len() - width;
        let end = match last {
            None if str::from_utf8(&input[start..]).is_err_and(|error| error.error_len().is_none()) => start,
            _ => input.len(),
        };
        self.0.extend_from_slice(&input[end..]);
        truncate(input, end)
    }

    #[must_use]
    pub fn finish(&mut self) -> Vec<u8> { mem::take(&mut self.0) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn prepend<'input>(pending: &mut Vec<u8>, input: Cow<'input, [u8]>) -> Cow<'input, [u8]> {
    match pending {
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
