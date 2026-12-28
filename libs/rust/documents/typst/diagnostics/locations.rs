use core::cell::OnceCell;
use core::ops::Range;
use std::error::Report;

use codespan_reporting::files::{self, Error, Files};
use ecow::EcoString;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rustc_hash::FxHashMap;
use typst_kit::diagnostics::DiagnosticWorld;
use typst_library::diag::{FileError, SourceDiagnostic};
use typst_syntax::{DiagSpan, DiagSpanKind, FileId, Lines, Source};

use super::{Coordinates, Diagnostic, Location, Position};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Default)]
struct File {
    name: EcoString,
    source: OnceCell<Option<Source>>,
    raw: OnceCell<Option<Lines<String>>>,
    positions: FxHashMap<(Coordinates, usize), Option<Position>>,
}

#[derive(Default)]
pub(super) struct Locations {
    files: FxHashMap<FileId, File>,
}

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

    pub(super) fn describe(&mut self, world: Option<&dyn DiagnosticWorld>, diagnostic: &SourceDiagnostic) -> Diagnostic {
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

impl<'files> Files<'files> for Locations {
    type FileId = (FileId, Coordinates);
    type Name = &'files str;
    type Source = &'files str;

    fn name(&'files self, (id, _): Self::FileId) -> Result<Self::Name, Error> { self.files.get(&id).map(|file| file.name.as_str()).ok_or(Error::FileMissing) }

    fn source(&'files self, id: Self::FileId) -> Result<Self::Source, Error> { self.lines(id).map(Lines::text) }

    fn line_index(&'files self, id: Self::FileId, byte_index: usize) -> Result<usize, Error> {
        match self.position(id, byte_index) {
            Some(position) => Ok(position.line),
            None => self.lines(id).map(|lines| lines.byte_to_line(byte_index).unwrap_or_else(|| lines.len_lines() - 1)),
        }
    }

    fn location(&'files self, id: Self::FileId, byte_index: usize) -> Result<files::Location, Error> { self.position(id, byte_index).map(Into::into).ok_or(Error::FileMissing) }

    fn line_range(&'files self, id: Self::FileId, line_index: usize) -> Result<Range<usize>, Error> {
        let lines = self.lines(id)?;
        lines.line_to_range(line_index).ok_or_else(|| Error::LineTooLarge { given: line_index, max: lines.len_lines() - 1 })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Position {
    fn new(lines: &Lines<String>, byte: usize) -> Option<Self> {
        let line = lines.byte_to_line(byte)?;
        let origin = lines.line_to_byte(line)?;
        let prefix = lines.text().get(origin..byte)?;
        let (utf16, utf32) = prefix.chars().fold((0, 0), |(units, scalars), character| (units + character.len_utf16(), scalars + 1));
        Some(Self { line, utf8: prefix.len(), utf16, utf32, offset_utf16: lines.byte_to_utf16(origin)? + utf16 })
    }
}

impl From<Position> for files::Location {
    fn from(value: Position) -> Self { Self { line_number: value.line + 1, column_number: value.utf32 + 1 } }
}
