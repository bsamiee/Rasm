use core::iter;
use std::error::Report;
use std::path::PathBuf;

use ecow::{EcoString, EcoVec};
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rustc_hash::FxHashMap;
use serde::Serialize;
use typst_kit::diagnostics::termcolor::NoColor;
use typst_kit::diagnostics::{DiagnosticFormat, DiagnosticWorld, emit};
use typst_library::diag::{FileError, Severity, SourceDiagnostic};
use typst_syntax::{DiagSpan, DiagSpanKind, FileId, Spanned};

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
    let mut locate = locator(world);
    render(world, diagnostics, format, |span| locate(span).is_some())
}

fn render<'source>(world: &dyn DiagnosticWorld, diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>, format: DiagnosticFormat, mut located: impl FnMut(DiagSpan) -> bool) -> String {
    let emitted = |report: &mut NoColor<Vec<u8>>, diagnostic: &SourceDiagnostic| {
        let start = report.get_ref().len();
        emit(report, world, iter::once(diagnostic), format).inspect_err(|error| {
            report.get_mut().truncate(start);
            tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), diagnostic = %diagnostic.message, "diagnostic location refused");
        })
    };
    let mut output = NoColor::new(Vec::new());
    diagnostics.into_iter().for_each(|diagnostic| {
        let mut printable = SourceDiagnostic {
            span: retained(diagnostic.span, &mut located),
            hints: diagnostic.hints.iter().map(|hint| Spanned::new(hint.v.clone(), retained(hint.span, &mut located))).collect(),
            trace: diagnostic.trace.iter().filter(|point| located(point.span.into())).cloned().collect(),
            ..diagnostic.clone()
        };
        let rendered = emitted(&mut output, &printable).or_else(|_| {
            printable.span = DiagSpan::detached();
            printable.trace = EcoVec::new();
            printable.hints.make_mut().iter_mut().for_each(|hint| hint.span = DiagSpan::detached());
            emitted(&mut output, &printable)
        });
        rendered.err().into_iter().for_each(|_| output.get_mut().extend(diagnostic.message.bytes().chain(*b"\n")));
    });
    String::from_utf8_lossy_owned(output.into_inner())
}

#[must_use]
pub fn locations<'source>(world: &dyn DiagnosticWorld, diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>) -> Vec<Diagnostic> {
    let mut locate = locator(world);
    describe(world, diagnostics, &mut locate)
}

fn describe<'source>(
    world: &dyn DiagnosticWorld,
    diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic>,
    mut locate: impl FnMut(DiagSpan) -> Option<(FileId, (usize, usize), (usize, usize))>,
) -> Vec<Diagnostic> {
    let mut location = |span| {
        locate(span).map(|(id, (line, column), (end_line, end_column))| Location {
            file: world.name(id).into(),
            line: line + 1,
            column: column + 1,
            end_line: end_line + 1,
            end_column: end_column + 1,
        })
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

fn retained(span: DiagSpan, located: &mut impl FnMut(DiagSpan) -> bool) -> DiagSpan {
    match span {
        span if located(span) => span,
        _ => DiagSpan::detached(),
    }
}

fn locator(world: &dyn DiagnosticWorld) -> impl FnMut(DiagSpan) -> Option<(FileId, (usize, usize), (usize, usize))> + '_ {
    let mut sources = FxHashMap::default();
    let mut files = FxHashMap::default();
    let refused = move |id| move |error: &FileError| tracing::warn!({ EXCEPTION_MESSAGE } = %Report::new(error), file = %world.name(id), "diagnostic source refused");
    let read_source = move |id| world.source(id).inspect_err(refused(id)).ok();
    let read_lines = move |id| world.file(id).and_then(|bytes| bytes.lines().map_err(FileError::from)).inspect_err(refused(id)).ok();
    move |span: DiagSpan| {
        let (id, lines, range) = match span.get() {
            DiagSpanKind::Detached => None,
            DiagSpanKind::Number { id, num, sub_range } => {
                let source = sources.entry(id).or_insert_with(|| read_source(id)).as_ref()?;
                Some((id, source.lines(), source.range(num, sub_range)?))
            }
            DiagSpanKind::Range { id, range } => {
                let lines = files.entry(id).or_insert_with(|| read_lines(id)).as_ref()?;
                Some((id, lines, range))
            }
        }?;
        Some((id, lines.byte_to_line_column(range.start)?, lines.byte_to_line_column(range.end)?))
    }
}

pub(crate) fn typst_error<'source>(world: &dyn DiagnosticWorld, diagnostics: impl IntoIterator<Item = &'source SourceDiagnostic> + Clone) -> TypstError {
    let mut locate = locator(world);
    let mut spans = FxHashMap::default();
    let mut cached = |span| *spans.entry(span).or_insert_with(|| locate(span));
    let report = render(world, diagnostics.clone(), DiagnosticFormat::Human, |span| cached(span).is_some());
    TypstError::Typst { diagnostics: describe(world, diagnostics, cached), report }
}
