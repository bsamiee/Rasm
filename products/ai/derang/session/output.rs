use core::num::NonZero;
use core::{fmt, iter, mem};
use std::collections::{BTreeMap, VecDeque};
use std::sync::Arc;

use anstream::adapter::StripBytes;
use itertools::{Either, Itertools as _};
use rasm_mcp::report::{Call, Row};

use super::Core;
use super::inspection::{Read, Subject};
use crate::tools::Derang;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct Origin {
    pub(super) program: Option<usize> = None,
    pub(super) label: Option<String> = None,
    pub(super) location: Option<String> = None,
    pub(super) quiet: bool = false,
}

#[derive(Debug, derive_more::Display)]
#[display("{}{text}", fmt::from_fn(|formatter| origin.label.as_ref().map_or(Ok(()), |label| write!(formatter, "[{label}] "))))]
pub(super) struct Line {
    origin: Arc<Origin>,
    text: String,
    clipped: bool,
}

impl Line {
    fn row(&self, first_program: usize) -> Row {
        let program = self.origin.program.filter(|&program| program > first_program).map(|program| format!("program {program}"));
        Row::new(["output"]).value(self).facts(iter::chain(self.origin.location.as_deref().map(Either::Left), program.map(Either::Right))).facts(self.clipped.then_some("line truncated"))
    }
}

#[derive(Debug, Default)]
pub(super) struct Output {
    lines: VecDeque<Line> = VecDeque::new(),
    next: u64 = 0,
    seen: u64 = 0,
    partial: BTreeMap<Arc<Origin>, (StripBytes, String, bool)> = BTreeMap::new(),
}

impl Output {
    const KEPT: usize = 4000;
    const LINE_BYTES: usize = 4096;

    pub(super) fn lines(&self) -> impl Iterator<Item = (u64, &Line)> { iter::zip(self.first().., &self.lines) }

    const fn first(&self) -> u64 { self.next.saturating_sub(self.lines.len().saturating_cast()) }

    pub(super) fn record(&mut self, origin: Origin, chunk: &str) {
        let (origin, (mut decoder, buffered, was_clipped)) = match self.partial.remove_entry(&origin) {
            Some(partial) => partial,
            None => (Arc::new(origin), (StripBytes::new(), String::new(), false)),
        };

        let (line, clipped) = decoder.strip_next(chunk.as_bytes()).fold((buffered, was_clipped), |carry, plain| {
            let (plain, carry) = match memchr::memrchr_iter(b'\n', plain).nth(Self::KEPT) {
                Some(last_dropped) => {
                    let (dropped, kept) = plain.split_at(last_dropped + 1);
                    self.next = self.next.strict_add(memchr::memchr_iter(b'\n', dropped).count().saturating_cast());
                    self.lines.clear();
                    (kept, (String::new(), false))
                }
                None => (plain, carry),
            };
            String::from_utf8_lossy(plain).split_inclusive('\n').fold(carry, |(mut carried, clipped), part| {
                let tail = part.strip_suffix('\n');
                let piece = tail.unwrap_or(part);
                let room = usize::from(!clipped) * Self::LINE_BYTES.saturating_sub(carried.len());
                let boundary = piece.floor_char_boundary(room);
                carried.push_str(piece.split_at(boundary).0);
                let clipped = clipped || boundary < piece.len();
                match tail {
                    Some(_) => {
                        carried.truncate(carried.strip_suffix('\r').map_or(carried.len(), str::len));
                        self.complete(origin.clone(), carried, clipped);
                        (String::new(), false)
                    }
                    None => (carried, clipped),
                }
            })
        });

        let saved = (!line.is_empty() || decoder != StripBytes::default()).then_some((origin, (decoder, line, clipped)));
        saved
            .as_ref()
            .filter(|_| self.partial.len() == Self::KEPT)
            .and_then(|_| self.partial.pop_first())
            .filter(|(_, (_, discarded, _))| !discarded.is_empty())
            .into_iter()
            .for_each(|(evicted, (_, discarded, truncated))| self.complete(evicted, discarded, truncated));
        self.partial.extend(saved);
    }

    pub(super) fn flush(&mut self) {
        let mut partial = mem::take(&mut self.partial);
        partial.retain(|origin, (decoder, line, clipped)| {
            (!line.is_empty()).then(|| self.complete(origin.clone(), mem::take(line), mem::take(clipped)));
            decoder != &StripBytes::default()
        });
        self.partial = partial;
    }

    fn complete(&mut self, origin: Arc<Origin>, text: String, clipped: bool) {
        self.lines.retain_back(Self::KEPT - 1);
        self.lines.push_back(Line { origin, text, clipped });
        self.next = self.next.strict_add(1);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn read(session: &Core, since: u64, program: Option<usize>) -> Row {
    session.state.send_modify(|held| {
        let output = &mut held.output;
        output.flush();
        let lines = output.lines().filter(|&(index, line)| index >= since && (program.is_none() || line.origin.program == program));
        let lost = NonZero::new(output.first().saturating_sub(since));
        let rows = lines.map(|(index, line)| (index.strict_add(1), line.row(session.first_program())));
        let head = Row::new(["output"]).facts(lost.map(|lost| format!("{lost} older lines dropped")));
        let (shown, cursor) = head.page(rows, |cursor| {
            let of = Subject::Output { since: cursor.copied().unwrap_or(output.next) };
            Call::new(Derang::read_tool_attr, &Read { session: session.id, of, program })
        });
        program.is_none().then(|| output.seen = output.seen.max(cursor.unwrap_or(output.next)));
        match cursor {
            Some(_) => shown,
            None => shown.value("none"),
        }
    })
}

pub(super) fn take_output(session: &Core, head: &str) -> Vec<Row> {
    const SHOWN_LINES: usize = 40;
    let first_program = session.first_program();
    session.state.send_modify(|held| {
        let output = &mut held.output;
        output.flush();
        let since = mem::replace(&mut output.seen, output.next);

        let known = mem::replace(&mut held.seen.children, held.debuggees.iter().map(|debuggee| debuggee.ended || debuggee.connection.is_closed()).collect());
        let changed = iter::zip(&held.debuggees, &held.seen.children).enumerate().skip(first_program.strict_add(1)).filter(|(index, (_, closed))| known.get(*index) != Some(*closed));
        let children = changed.map(|(index, (debuggee, closed))| {
            let facts = iter::chain(debuggee.pid.map(|pid| Either::Left(format!("pid {pid}"))), closed.then_some(Either::Right("ended")));
            Row::new([format_args!("child {index}")]).value(&debuggee.name).facts(facts)
        });

        let start = output.first();
        let fresh = output.lines.iter().skip(since.saturating_sub(start).saturating_cast()).rev().filter(|line| !line.origin.quiet);
        let mut runs = fresh.dedup_by_with_count(|first, next| (&first.text, &first.origin, first.clipped) == (&next.text, &next.origin, next.clipped));
        let latest = runs.by_ref().take(SHOWN_LINES).collect_vec();
        let skipped = runs.count();
        let read = Read { session: session.id, of: Subject::Output { since }, .. };
        let lost = start.saturating_sub(since);
        let earlier = (skipped > 0 || lost > 0).then(|| {
            let facts = [NonZero::new(skipped).map(|count| format!("{count} earlier")), NonZero::new(lost).map(|count| format!("{count} older lines dropped"))];
            Row::new([head]).facts(facts.into_iter().flatten()).call(Call::new(Derang::read_tool_attr, &read))
        });
        let shown = latest.into_iter().rev().map(|(times, line)| line.row(first_program).facts((times > 1).then(|| format!("{times} times"))).cut(0));
        children.chain(earlier).chain(shown).collect()
    })
}
