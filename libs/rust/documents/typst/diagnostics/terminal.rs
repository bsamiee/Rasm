use core::fmt;
use core::ops::Range;
use std::error::Report;

use codespan_reporting::diagnostic::{self, Label, LabelStyle};
use codespan_reporting::files::{self, Error, Files};
use codespan_reporting::term::termcolor::NoColor;
use codespan_reporting::term::{self, Config, DisplayStyle, WriteStyle};
use itertools::{Either, Itertools as _};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use typst_kit::diagnostics::{DiagnosticFormat, DiagnosticWorld};
use typst_library::diag::{Severity, SourceDiagnostic};
use typst_syntax::{FileId, Lines};

use super::{Coordinates, Diagnostic, Location, Locations, Position};

// --- [FILES] ---------------------------------------------------------------------------

impl From<Position> for files::Location {
    fn from(value: Position) -> Self { Self { line_number: value.line + 1, column_number: value.utf32 + 1 } }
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

impl fmt::Display for Location {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let files::Location { line_number, column_number } = self.start.into();
        write!(f, "{}:{line_number}:{column_number}", self.file)
    }
}

// --- [REPORTS] -------------------------------------------------------------------------

pub(super) fn plain<'source, T, R>(
    world: Option<&dyn DiagnosticWorld>,
    format: DiagnosticFormat,
    diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>,
    retain: impl Fn(Diagnostic) -> T,
) -> (R, String)
where
    R: FromIterator<T>,
{
    let mut locations = Locations::default();
    let mut writer = NoColor::new(Vec::new());
    let config = Config {
        display_style: match format {
            DiagnosticFormat::Human => DisplayStyle::Rich,
            DiagnosticFormat::Short => DisplayStyle::Short,
        },
        tab_width: 2,
        ..Config::default()
    };
    let result = diagnostics
        .into_iter()
        .map(|source| {
            let diagnostic = locations.describe(world, source);
            let start = writer.get_ref().len();
            diagnostic.emit(&mut writer, &config, &locations).unwrap_or_else(|error| {
                tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(&error), "cannot render diagnostic");
                writer.get_mut().truncate(start);
                writer.get_mut().extend(diagnostic.message.bytes().chain(*b"\n"));
            });
            retain(diagnostic)
        })
        .collect();
    (result, String::from_utf8_lossy_owned(writer.into_inner()))
}

impl Location {
    fn label(&self, style: LabelStyle) -> Label<(FileId, Coordinates)> { Label::new(style, (self.id, self.coordinates), self.range.clone()) }
}

impl Diagnostic {
    pub(super) fn emit(&self, writer: &mut (impl WriteStyle + ?Sized), config: &Config, locations: &Locations) -> Result<(), Error> {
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
                diagnostic.with_labels(labels).with_notes_iter(core::iter::chain(
                    notes,
                    self.trace.iter().map(|(point, location)| match location {
                        Some(location) => format!("{point} at {location}"),
                        None => point.to_string(),
                    }),
                ))
            }
        };
        term::emit_to_write_style(writer, config, locations, &diagnostic)
    }
}
