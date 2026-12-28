use core::convert::identity;
use core::hash::Hash;
use core::ops::Range;

use codespan_reporting::files::Error;
use codespan_reporting::term::{Config, WriteStyle};
use ecow::EcoString;
use indexmap::IndexMap;
use rustc_hash::FxHashMap;
use serde::ser::SerializeSeq as _;
use serde::{Serialize, Serializer};
use typst_kit::diagnostics::{DiagnosticFormat, DiagnosticWorld};
use typst_library::diag::{Severity, SourceDiagnostic, Tracepoint};
use typst_syntax::FileId;

use self::locations::Locations;
use crate::TypstError;

// --- [MODULES] -------------------------------------------------------------------------

mod locations;
mod terminal;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SOURCE_RANGES]

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Coordinates {
    Source,
    File,
}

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

// --- [MESSAGES]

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

// --- [FILE_REVISIONS]

#[derive(Debug, Clone)]
pub struct Revision<K, V> {
    pub mut(self) files: IndexMap<Option<K>, Vec<Diagnostic<(K, V)>>>,
}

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

// --- [REPORTING]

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

// --- [SERIALIZATION]

fn trace<F, S>(frames: &[(Tracepoint, Option<Location<F>>)], serializer: S) -> Result<S::Ok, S::Error>
where
    F: Serialize,
    S: Serializer,
{
    let mut sequence = serializer.serialize_seq(Some(frames.len()))?;
    frames.iter().try_for_each(|(point, location)| sequence.serialize_element(&(format_args!("{point}"), location)))?;
    sequence.end()
}
