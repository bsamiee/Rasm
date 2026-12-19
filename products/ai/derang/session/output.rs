use core::num::NonZero;
use core::{fmt, iter, mem};
use std::collections::{BTreeMap, VecDeque};
use std::sync::Arc;

use itertools::{Either, Itertools as _};
use rasm_mcp::report::{Call, Row};

use super::Core;
use super::inspection::{Read, Subject};
use crate::tools::Derang;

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
}

impl Line {
    fn row(&self, first_program: usize) -> Row {
        let program = self.origin.program.filter(|&program| program > first_program).map(|program| format!("program {program}"));
        Row::new(["output"]).value(self).facts(iter::chain(self.origin.location.as_deref().map(Either::Left), program.map(Either::Right)))
    }
}

#[derive(Debug, Default)]
pub(super) struct Output {
    lines: VecDeque<Line> = VecDeque::new(),
    next: u64 = 0,
    seen: u64 = 0,
    partial: BTreeMap<Arc<Origin>, String> = BTreeMap::new(),
}

impl Output {
    const KEPT: usize = 4000;

    const fn first(&self) -> u64 { self.next.saturating_sub(self.lines.len().saturating_cast()) }

    pub(super) fn lines(&self) -> impl Iterator<Item = (u64, &Line)> { iter::zip(self.first().., &self.lines) }

    pub(super) fn record(&mut self, origin: &Origin, text: &str) {
        let (origin, mut buffered) = match self.partial.remove_entry(origin) {
            Some(partial) => partial,
            None => (Arc::new(origin.clone()), String::with_capacity(text.len())),
        };
        let start = buffered.len();
        buffered.extend(anstream::adapter::strip_str(text));
        let rest = match buffered.split_at(start).1.rfind('\n') {
            None => buffered,
            Some(at) => {
                let (lines, rest) = buffered.split_at(start + at + 1);
                self.complete(&origin, lines);
                rest.to_owned()
            }
        };
        self.partial.extend((!rest.is_empty()).then_some((origin, rest)));
    }

    pub(super) fn flush(&mut self) {
        let partial = mem::take(&mut self.partial);
        let new = partial.len();
        self.lines.retain_back(Self::KEPT.saturating_sub(new));
        self.lines.extend(partial.into_iter().skip(new.saturating_sub(Self::KEPT)).map(|(origin, text)| Line { origin, text }));
        self.next = self.next.strict_add(new.saturating_cast());
    }

    fn complete(&mut self, origin: &Arc<Origin>, text: &str) {
        let breaks = text.as_bytes();
        let new = memchr::memchr_iter(b'\n', breaks).count();
        let kept = memchr::memrchr_iter(b'\n', breaks).nth(Self::KEPT).map_or(0, |byte| byte + 1);
        self.lines.retain_back(Self::KEPT.saturating_sub(new));
        self.lines.extend(text.split_at(kept).1.lines().map(|line| Line { origin: origin.clone(), text: line.to_owned() }));
        self.next = self.next.strict_add(new.saturating_cast());
    }
}

pub(super) fn read(session: &Core, since: u64, program: Option<usize>) -> Row {
    let mut page = Row::new(["output"]);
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
        page = match cursor {
            Some(_) => shown,
            None => shown.value("none"),
        };
        program.is_none().then(|| output.seen = output.seen.max(cursor.unwrap_or(output.next)));
    });
    page
}

pub(super) fn take_output(session: &Core, head: &str) -> Vec<Row> {
    const SHOWN_LINES: usize = 40;
    let (first_program, mut rows) = (session.first_program(), Vec::new());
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
        let mut runs = fresh.dedup_by_with_count(|earlier, later| (&earlier.text, &earlier.origin) == (&later.text, &later.origin));
        let latest = runs.by_ref().take(SHOWN_LINES).collect_vec();
        let skipped = runs.count();
        let read = Read { session: session.id, of: Subject::Output { since }, .. };
        let lost = start.saturating_sub(since);
        let earlier = (skipped > 0 || lost > 0).then(|| {
            let facts = [NonZero::new(skipped).map(|count| format!("{count} earlier")), NonZero::new(lost).map(|count| format!("{count} older lines dropped"))];
            Row::new([head]).facts(facts.into_iter().flatten()).call(Call::new(Derang::read_tool_attr, &read))
        });
        let shown = latest.into_iter().rev().map(|(times, line)| line.row(first_program).facts((times > 1).then(|| format!("{times} times"))).cut(0));
        rows = children.chain(earlier).chain(shown).collect();
    });
    rows
}
