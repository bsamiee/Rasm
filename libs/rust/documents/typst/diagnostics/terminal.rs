use core::fmt;
use std::error::Report;

use codespan_reporting::diagnostic::{self, Label, LabelStyle};
use codespan_reporting::files::{self, Error};
use codespan_reporting::term::termcolor::NoColor;
use codespan_reporting::term::{self, Config, DisplayStyle, WriteStyle};
use itertools::{Either, Itertools as _};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use typst_kit::diagnostics::{DiagnosticFormat, DiagnosticWorld};
use typst_library::diag::{Severity, SourceDiagnostic};
use typst_syntax::FileId;

use super::{Coordinates, Diagnostic, Location, Locations};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

impl Location {
    fn label(&self, style: LabelStyle) -> Label<(FileId, Coordinates)> { Label::new(style, (self.id, self.coordinates), self.range.clone()) }
}

impl fmt::Display for Location {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let files::Location { line_number, column_number } = self.start.into();
        write!(f, "{}:{line_number}:{column_number}", self.file)
    }
}
