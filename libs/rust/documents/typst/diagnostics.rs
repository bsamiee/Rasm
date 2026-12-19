use core::iter;
use std::error::Report;
use std::path::PathBuf;

use ecow::{EcoString, EcoVec};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use serde::Serialize;
use typst_kit::diagnostics::termcolor::NoColor;
use typst_kit::diagnostics::{DiagnosticFormat, DiagnosticWorld, emit};
use typst_library::diag::{FileError, Severity, SourceDiagnostic};
use typst_syntax::{DiagSpan, DiagSpanKind, Spanned};

use crate::TypstError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Serialize)]
#[serde(remote = "Severity", rename_all = "lowercase")]
enum SeverityText {
    Error,
    Warning,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize)]
pub struct Location {
    pub file: PathBuf,
    pub line: usize,
    pub column: usize,
    pub end_line: usize,
    pub end_column: usize,
}

#[derive(Debug, Clone, Serialize)]
pub struct Diagnostic {
    #[serde(with = "SeverityText")]
    pub severity: Severity,
    #[serde(flatten)]
    pub location: Option<Location>,
    pub message: EcoString,
    pub hints: Vec<(EcoString, Option<Location>)>,
    pub trace: Vec<(String, Location)>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn report<'source>(world: &dyn DiagnosticWorld, diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>, format: DiagnosticFormat) -> String {
    let detached = |diagnostic: &SourceDiagnostic| SourceDiagnostic {
        span: DiagSpan::detached(),
        trace: EcoVec::new(),
        hints: diagnostic.hints.iter().map(|hint| Spanned::new(hint.v.clone(), DiagSpan::detached())).collect(),
        ..diagnostic.clone()
    };
    let emitted = |report: &mut NoColor<Vec<u8>>, diagnostic: &SourceDiagnostic| {
        let start = report.get_ref().len();
        emit(report, world, iter::once(diagnostic), format).inspect_err(|error| {
            report.get_mut().truncate(start);
            tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), diagnostic = %diagnostic.message, "diagnostic location refused");
        })
    };
    let mut output = NoColor::new(Vec::new());
    diagnostics.into_iter().for_each(|diagnostic| {
        let rendered = emitted(&mut output, diagnostic).or_else(|_| emitted(&mut output, &detached(diagnostic)));
        rendered.err().into_iter().for_each(|_| output.get_mut().extend(diagnostic.message.bytes().chain(*b"\n")));
    });
    String::from_utf8_lossy_owned(output.into_inner())
}

#[must_use]
pub fn locations<'source>(world: &dyn DiagnosticWorld, diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>) -> Vec<Diagnostic> {
    let location = |span: DiagSpan| {
        let id = span.id()?;
        let refused = |error: &FileError| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), file = %world.name(id), "diagnostic source refused");
        let (lines, range) = match span.get() {
            DiagSpanKind::Detached => None,
            DiagSpanKind::Number { num, sub_range, .. } => {
                let source = world.source(id).inspect_err(refused).ok()?;
                source.range(num, sub_range).map(|range| (source.lines().clone(), range))
            }
            DiagSpanKind::Range { range, .. } => world.file(id).and_then(|bytes| bytes.lines().map_err(FileError::from)).inspect_err(refused).ok().map(|lines| (lines, range)),
        }?;
        let (line, column) = lines.byte_to_line_column(range.start)?;
        let (end_line, end_column) = lines.byte_to_line_column(range.end)?;
        Some(Location { file: world.name(id).into(), line: line + 1, column: column + 1, end_line: end_line + 1, end_column: end_column + 1 })
    };
    diagnostics
        .into_iter()
        .map(|diagnostic| Diagnostic {
            severity: diagnostic.severity,
            location: location(diagnostic.span),
            message: diagnostic.message.clone(),
            hints: diagnostic.hints.iter().map(|hint| (hint.v.clone(), location(hint.span))).collect(),
            trace: diagnostic.trace.iter().filter_map(|point| location(point.span.into()).map(|location| (point.v.to_string(), location))).collect(),
        })
        .collect()
}

pub(crate) fn typst_error<'source>(world: &dyn DiagnosticWorld, diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic> + Clone) -> TypstError {
    TypstError::Typst { diagnostics: locations(world, diagnostics.clone()), report: report(world, diagnostics, DiagnosticFormat::Human) }
}
