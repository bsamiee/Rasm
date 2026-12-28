use core::cell::OnceCell;
use core::fmt;
use core::ops::Range;
use std::error::Report;
use std::path::{self, PathBuf};

use codespan_reporting::diagnostic::{self, Label, LabelStyle};
use codespan_reporting::files::{Error, Files};
use codespan_reporting::term::termcolor::NoColor;
use codespan_reporting::term::{self, Config, DisplayStyle, WriteStyle};
use ecow::EcoString;
use itertools::{Either, Itertools as _};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rustc_hash::FxHashMap;
use serde::Serialize;
use typst_kit::diagnostics::{DiagnosticFormat, DiagnosticWorld};
use typst_library::diag::{FileError, Severity, SourceDiagnostic};
use typst_syntax::{DiagSpan, DiagSpanKind, FileId, Lines, Source};

use crate::TypstError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize)]
pub struct Location {
    #[serde(skip)]
    pub id: FileId,
    pub range: Range<usize>,
    pub coordinates: Coordinates,
    pub file: PathBuf,
    pub line: usize,
    pub column: usize,
    pub end_line: usize,
    pub end_column: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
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

#[derive(Debug, Clone, Serialize)]
pub struct Diagnostic {
    #[serde(with = "SeverityText")]
    pub severity: Severity,
    #[serde(flatten)]
    pub location: Option<Location>,
    pub message: EcoString,
    pub hints: Vec<(EcoString, Option<Location>)>,
    pub trace: Vec<(String, Option<Location>)>,
}

struct Locations<'world> {
    world: &'world dyn DiagnosticWorld,
    files: FxHashMap<FileId, File>,
}

#[derive(Default)]
struct File {
    name: PathBuf,
    source: OnceCell<Option<Source>>,
    raw: OnceCell<Option<Lines<String>>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn locations<'source>(world: &dyn DiagnosticWorld, diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>) -> Vec<Diagnostic> {
    let mut locations = Locations::new(world);
    diagnostics.into_iter().map(|diagnostic| locations.describe(diagnostic)).collect()
}

#[must_use]
pub fn report<'source>(world: &dyn DiagnosticWorld, diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>, format: DiagnosticFormat) -> String {
    plain(world, format, |render| diagnostics.into_iter().for_each(|source| drop(render(source)))).1
}

pub fn emit<'source>(
    writer: &mut (impl WriteStyle + ?Sized),
    config: &Config,
    world: &dyn DiagnosticWorld,
    diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>,
) -> Result<(), Error> {
    let mut locations = Locations::new(world);
    diagnostics.into_iter().try_for_each(|source| locations.describe(source).emit(writer, config, &locations))
}

pub(crate) fn typst_error<'source>(world: &dyn DiagnosticWorld, diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>) -> TypstError {
    let (diagnostics, report) = plain(world, DiagnosticFormat::Human, |render| diagnostics.into_iter().map(render).collect());
    TypstError::Diagnostics { diagnostics, report, world: None }
}

fn plain<T>(world: &dyn DiagnosticWorld, format: DiagnosticFormat, consume: impl FnOnce(&mut dyn FnMut(&SourceDiagnostic) -> Diagnostic) -> T) -> (T, String) {
    let mut locations = Locations::new(world);
    let mut writer = NoColor::new(Vec::new());
    let config = Config {
        display_style: match format {
            DiagnosticFormat::Human => DisplayStyle::Rich,
            DiagnosticFormat::Short => DisplayStyle::Short,
        },
        tab_width: 2,
        ..Config::default()
    };
    let result = consume(&mut |source| {
        let diagnostic = locations.describe(source);
        let start = writer.get_ref().len();
        diagnostic.emit(&mut writer, &config, &locations).unwrap_or_else(|error| {
            tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(&error), "cannot render diagnostic");
            writer.get_mut().truncate(start);
            writer.get_mut().extend(diagnostic.message.bytes().chain([b'\n']));
        });
        diagnostic
    });
    (result, String::from_utf8_lossy_owned(writer.into_inner()))
}

// --- [LOCATIONS] -----------------------------------------------------------------------

impl<'world> Locations<'world> {
    fn new(world: &'world dyn DiagnosticWorld) -> Self { Self { world, files: FxHashMap::default() } }

    fn describe(&mut self, diagnostic: &SourceDiagnostic) -> Diagnostic {
        Diagnostic {
            severity: diagnostic.severity,
            location: self.resolve(diagnostic.span),
            message: diagnostic.message.clone(),
            hints: diagnostic.hints.iter().map(|hint| (hint.v.clone(), self.resolve(hint.span))).collect(),
            trace: diagnostic.trace.iter().map(|point| (point.v.to_string(), self.resolve(point.span.into()))).collect(),
        }
    }

    fn resolve(&mut self, span: DiagSpan) -> Option<Location> {
        let id = span.id()?;
        let file = self.files.entry(id).or_insert_with(|| File { name: self.world.name(id).into(), ..File::default() });
        let unreadable = |error: &FileError| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), file = %file.name.display(), "cannot read diagnostic text");
        let (coordinates, lines, range) = match span.get() {
            DiagSpanKind::Detached => None,
            DiagSpanKind::Number { num, sub_range, .. } => {
                let source = file.source.get_or_init(|| self.world.source(id).inspect_err(unreadable).ok()).as_ref()?;
                let whole = source.range(num, None)?;
                let range = match sub_range {
                    Some(part) => (part.to_relative().end <= whole.len()).then(|| part.to_absolute(whole.start)),
                    None => Some(whole),
                }?;
                Some((Coordinates::Source, source.lines(), range))
            }
            DiagSpanKind::Range { range, .. } => {
                let lines = file.raw.get_or_init(|| self.world.file(id).and_then(|file| file.lines().map_err(FileError::from)).inspect_err(unreadable).ok()).as_ref()?;
                Some((Coordinates::File, lines, range))
            }
        }?;
        lines.text().get(range.clone())?;
        let (line, column) = lines.byte_to_line_column(range.start)?;
        let (end_line, end_column) = lines.byte_to_line_column(range.end)?;
        Some(Location {
            id,
            range,
            coordinates,
            file: file.name.clone(),
            line: line + 1,
            column: column + 1,
            end_line: end_line + 1,
            end_column: end_column + 1,
        })
    }

    fn lines(&self, (id, coordinates): (FileId, Coordinates)) -> Result<&Lines<String>, Error> {
        self.files.get(&id).and_then(|file| match coordinates {
            Coordinates::Source => file.source.get()?.as_ref().map(Source::lines),
            Coordinates::File => file.raw.get()?.as_ref(),
        }).ok_or(Error::FileMissing)
    }
}

impl<'files> Files<'files> for Locations<'_> {
    type FileId = (FileId, Coordinates);
    type Name = path::Display<'files>;
    type Source = &'files str;

    fn name(&'files self, (id, _): Self::FileId) -> Result<Self::Name, Error> {
        self.files.get(&id).map(|file| file.name.display()).ok_or(Error::FileMissing)
    }

    fn source(&'files self, id: Self::FileId) -> Result<Self::Source, Error> { self.lines(id).map(Lines::text) }

    fn line_index(&'files self, id: Self::FileId, given: usize) -> Result<usize, Error> {
        let lines = self.lines(id)?;
        Ok(lines.byte_to_line(given).unwrap_or_else(|| lines.len_lines() - 1))
    }

    fn line_range(&'files self, id: Self::FileId, given: usize) -> Result<Range<usize>, Error> {
        let lines = self.lines(id)?;
        lines.line_to_range(given).ok_or_else(|| Error::LineTooLarge { given, max: lines.len_lines() - 1 })
    }
}

// --- [REPORTS] -------------------------------------------------------------------------

impl Location {
    fn label(&self, style: LabelStyle) -> Label<(FileId, Coordinates)> { Label::new(style, (self.id, self.coordinates), self.range.clone()) }
}

impl fmt::Display for Location {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result { write!(formatter, "{}:{}:{}", self.file.display(), self.line, self.column) }
}

impl Diagnostic {
    fn emit(&self, writer: &mut (impl WriteStyle + ?Sized), config: &Config, locations: &Locations<'_>) -> Result<(), Error> {
        let diagnostic = match self.severity {
            Severity::Error => diagnostic::Diagnostic::error(),
            Severity::Warning => diagnostic::Diagnostic::warning(),
        }
        .with_message(self.message.as_str())
        .with_labels_iter(self.location.iter().map(|location| location.label(LabelStyle::Primary)));
        let diagnostic = match config.display_style {
            DisplayStyle::Short => diagnostic,
            DisplayStyle::Rich | DisplayStyle::Medium => {
                let (labels, notes): (Vec<_>, Vec<_>) = self.hints.iter().partition_map(|(message, location)| match (&config.display_style, location) {
                    (DisplayStyle::Rich, Some(location)) => Either::Left(location.label(LabelStyle::Secondary).with_message(message)),
                    (_, Some(location)) => Either::Right(format!("hint: {message} at {location}")),
                    (_, None) => Either::Right(format!("hint: {message}")),
                });
                diagnostic.with_labels(labels).with_notes_iter(notes.into_iter().chain(self.trace.iter().map(|(message, location)| match location {
                    Some(location) => format!("{message} at {location}"),
                    None => message.clone(),
                })))
            }
        };
        term::emit_to_write_style(writer, config, locations, &diagnostic)
    }
}
