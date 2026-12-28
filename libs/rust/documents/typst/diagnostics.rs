use core::cell::OnceCell;
use core::convert::identity;
use core::hash::Hash;
use core::ops::Range;
use std::error::Report;

use codespan_reporting::files::Error;
use codespan_reporting::term::{Config, WriteStyle};
use ecow::EcoString;
use indexmap::IndexMap;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rustc_hash::FxHashMap;
use serde::ser::SerializeSeq as _;
use serde::{Serialize, Serializer};
use typst_kit::diagnostics::{DiagnosticFormat, DiagnosticWorld};
use typst_library::diag::{FileError, Severity, SourceDiagnostic, Tracepoint};
use typst_syntax::{DiagSpan, DiagSpanKind, FileId, Lines, Source};

use crate::TypstError;

mod terminal;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct Position {
    pub line: usize,
    pub utf8: usize,
    pub utf16: usize,
    pub utf32: usize,
    pub offset_utf16: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Location<F = EcoString> {
    #[serde(skip)]
    pub id: FileId,
    pub range: Range<usize>,
    pub coordinates: Coordinates,
    pub file: F,
    pub start: Position,
    pub end: Position,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Coordinates {
    Source,
    File,
}

#[derive(Serialize)]
#[serde(remote = "Severity", rename_all = "lowercase")]
enum SeverityText {
    Error,
    Warning,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Diagnostic<F = EcoString> {
    #[serde(with = "SeverityText")]
    pub severity: Severity,
    #[serde(flatten)]
    pub location: Option<Location<F>>,
    pub message: EcoString,
    pub hints: Vec<(EcoString, Option<Location<F>>)>,
    #[serde(serialize_with = "trace")]
    pub trace: Vec<(Tracepoint, Option<Location<F>>)>,
}

#[derive(Debug, Clone)]
pub struct Revision<K, V> {
    pub mut(self) files: IndexMap<Option<K>, Vec<Diagnostic<(K, V)>>>,
}

#[derive(Default)]
struct Locations {
    files: FxHashMap<FileId, File>,
}

#[derive(Default)]
struct File {
    name: EcoString,
    source: OnceCell<Option<Source>>,
    raw: OnceCell<Option<Lines<String>>>,
    positions: FxHashMap<(Coordinates, usize), Option<Position>>,
}

// --- [REVISIONS] -----------------------------------------------------------------------

impl<K, V> Revision<K, V>
where
    K: Clone + Hash + Eq,
    V: Clone,
{
    #[must_use]
    pub fn new(mut address: impl FnMut(FileId, Coordinates) -> (K, V), diagnostics: impl IntoIterator<Item = Diagnostic>) -> Self {
        let mut addresses = FxHashMap::default();
        let mut bind = |location: Location| {
            let file = addresses.entry((location.id, location.coordinates)).or_insert_with_key(|&(id, coordinates)| address(id, coordinates)).clone();
            Location { file, ..location }
        };
        let mut files = IndexMap::<_, Vec<_>>::new();
        diagnostics.into_iter().for_each(|diagnostic| {
            let location = diagnostic.location.map(&mut bind);
            let key = location.as_ref().map(|location| location.file.0.clone());
            files.entry(key).or_default().push(Diagnostic {
                location,
                hints: diagnostic.hints.into_iter().map(|(hint, site)| (hint, site.map(&mut bind))).collect(),
                trace: diagnostic.trace.into_iter().map(|(point, site)| (point, site.map(&mut bind))).collect(),
                ..diagnostic
            });
        });
        Self { files }
    }

    pub fn changes<'revision>(&'revision self, next: &'revision Self) -> impl Iterator<Item = (Option<&'revision K>, &'revision [Diagnostic<(K, V)>])>
    where V: PartialEq {
        let removed = self.files.keys().filter(|&key| !next.files.contains_key(key)).map(|key| (key.as_ref(), [].as_slice()));
        let changed = next.files.iter().filter(|&(key, entries)| self.files.get(key) != Some(entries)).map(|(key, entries)| (key.as_ref(), entries.as_slice()));
        removed.chain(changed)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn locations<'source>(world: &dyn DiagnosticWorld, diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>) -> impl Iterator<Item = Diagnostic> {
    let mut locations = Locations::default();
    diagnostics.into_iter().map(move |diagnostic| locations.describe(Some(world), diagnostic))
}

#[must_use]
pub fn report<'source>(world: &dyn DiagnosticWorld, diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>, format: DiagnosticFormat) -> String {
    let ((), report) = terminal::plain(Some(world), format, diagnostics, drop);
    report
}

pub fn emit<'source>(writer: &mut (impl WriteStyle + ?Sized), config: &Config, world: &dyn DiagnosticWorld, diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>) -> Result<(), Error> {
    let mut locations = Locations::default();
    diagnostics.into_iter().try_for_each(|source| locations.describe(Some(world), source).emit(writer, config, &locations))
}

pub(crate) fn typst_error<'source>(world: Option<&dyn DiagnosticWorld>, diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>) -> TypstError {
    let (diagnostics, report) = terminal::plain(world, DiagnosticFormat::Human, diagnostics, identity);
    TypstError::Diagnostics { diagnostics, report, world: None }
}

// --- [LOCATIONS] -----------------------------------------------------------------------

impl Locations {
    fn lines(&self, (id, coordinates): (FileId, Coordinates)) -> Result<&Lines<String>, Error> {
        self.files
            .get(&id)
            .and_then(|file| match coordinates {
                Coordinates::Source => file.source.get()?.as_ref().map(Source::lines),
                Coordinates::File => file.raw.get()?.as_ref(),
            })
            .ok_or(Error::FileMissing)
    }

    fn position(&self, (id, coordinates): (FileId, Coordinates), byte: usize) -> Option<Position> { *self.files.get(&id)?.positions.get(&(coordinates, byte))? }

    fn describe(&mut self, world: Option<&dyn DiagnosticWorld>, diagnostic: &SourceDiagnostic) -> Diagnostic {
        let mut resolve = |span| self.resolve(world?, span);
        Diagnostic {
            severity: diagnostic.severity,
            location: resolve(diagnostic.span),
            message: diagnostic.message.clone(),
            hints: diagnostic.hints.iter().map(|hint| (hint.v.clone(), resolve(hint.span))).collect(),
            trace: diagnostic.trace.iter().map(|point| (point.v.clone(), resolve(point.span.into()))).collect(),
        }
    }

    fn resolve(&mut self, world: &dyn DiagnosticWorld, span: DiagSpan) -> Option<Location> {
        let id = span.id()?;
        let file = self.files.entry(id).or_insert_with(|| File { name: world.name(id).into(), ..File::default() });
        let unreadable = |error: &FileError| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), file = %file.name, "cannot read diagnostic text");
        let (coordinates, lines, range) = match span.get() {
            DiagSpanKind::Detached => None,
            DiagSpanKind::Number { num, sub_range, .. } => {
                let source = file.source.get_or_init(|| world.source(id).inspect_err(unreadable).ok()).as_ref()?;
                let whole = source.range(num, None)?;
                let range = match sub_range {
                    Some(part) => (part.to_relative().end <= whole.len()).then(|| part.to_absolute(whole.start)),
                    None => Some(whole),
                }?;
                Some((Coordinates::Source, source.lines(), range))
            }
            DiagSpanKind::Range { range, .. } => {
                let lines = file.raw.get_or_init(|| world.file(id).and_then(|bytes| bytes.lines().map_err(FileError::from)).inspect_err(unreadable).ok()).as_ref()?;
                Some((Coordinates::File, lines, range))
            }
        }?;
        (range.start <= range.end).then_some(())?;
        let mut position = |byte| *file.positions.entry((coordinates, byte)).or_insert_with(|| Position::new(lines, byte));
        let start = position(range.start)?;
        let end = position(range.end)?;
        Some(Location { id, range, coordinates, file: file.name.clone(), start, end })
    }
}

impl Position {
    fn new(lines: &Lines<String>, byte: usize) -> Option<Self> {
        let line = lines.byte_to_line(byte)?;
        let origin = lines.line_to_byte(line)?;
        let prefix = lines.text().get(origin..byte)?;
        let (utf16, utf32) = prefix.chars().fold((0, 0), |(units, scalars), character| (units + character.len_utf16(), scalars + 1));
        Some(Self { line, utf8: prefix.len(), utf16, utf32, offset_utf16: lines.byte_to_utf16(origin)? + utf16 })
    }
}

fn trace<F, S>(frames: &[(Tracepoint, Option<Location<F>>)], serializer: S) -> Result<S::Ok, S::Error>
where
    F: Serialize,
    S: Serializer,
{
    let mut sequence = serializer.serialize_seq(Some(frames.len()))?;
    frames.iter().try_for_each(|(point, location)| sequence.serialize_element(&(format_args!("{point}"), location)))?;
    sequence.end()
}
