use core::any::type_name;
use core::error::Error;
use core::iter;
use core::ops::Range;
use std::error::Report;
use std::sync::LazyLock;

use ecow::EcoString;
use itertools::Itertools as _;
use merman::RenderError;
use merman::model::SourceSpan;
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rustc_hash::FxHashMap;
use typst::World as _;
use typst::diag::SourceDiagnostic;
use typst::foundations::{Content, Label, NativeElement as _, NativeType as _, Recipe, Repr, Str, Transformation, elem, ty};
use typst::introspection::Introspector;
use typst::syntax::ast::{AstNode as _, Raw, Text};
use typst::syntax::{DiagSpan, FileId, Source, Span, SubRange, SyntaxNode};
use typst_kit::diagnostics::DiagnosticWorld as _;
use typst_utils::PicoStr;

use super::BlockId;
use super::show::language;
use crate::files::UTF8_BOM;
use crate::{Project, Sources};

// --- [TYPES] ---------------------------------------------------------------------------

#[ty]
#[derive(Debug, Clone, Eq, PartialEq, Hash)]
pub(super) struct Origin {
    pub(super) text: Str,
    pub(super) span: Span,
    pub(super) file: Option<FileId>,
}

impl Repr for Origin {
    fn repr(&self) -> EcoString { Self::NAME.into() }
}

impl Origin {
    pub(super) fn marker(self) -> Content {
        static LABEL: LazyLock<Option<Label>> = LazyLock::new(|| Label::new(PicoStr::intern(type_name::<Placement>())));
        let span = self.span;
        let marker = Placement::new(self).pack().spanned(span);
        match *LABEL {
            Some(label) => marker.labelled(label),
            None => marker,
        }
        .styled(Recipe::new(Some(Placement::ELEM.select()), Transformation::Content(Content::empty()), Span::detached()))
    }
}

#[elem]
struct Placement {
    #[required]
    origin: Origin,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SOURCE_BLOCKS]

pub(super) fn raws(source: &Source) -> impl Iterator<Item = Raw<'_>> {
    let mut remaining = vec![source.root()];
    iter::from_fn(move || {
        let node = remaining.pop()?;
        remaining.extend(node.children().rev());
        Some(node)
    })
    .filter_map(SyntaxNode::cast::<Raw<'_>>)
    .filter(|raw| raw.lang().is_some_and(|lang| lang.get() == language()))
}

pub(super) fn placements(layout: &dyn Introspector) -> Vec<Origin> {
    layout.query(&Placement::ELEM.select()).into_iter().filter_map(|content| content.to_packed::<Placement>().map(|placement| placement.origin.clone())).collect()
}

pub(super) fn identify(world: &Project<Sources>, placed: Vec<Origin>) -> impl Iterator<Item = (BlockId, Origin)> {
    let files = world
        .files
        .dependencies()
        .filter(|(file, dependency)| file.vpath().extension() == Some("mmd") && dependency.source.is_none())
        .filter_map(|(file, dependency)| {
            let bytes = readable(file, dependency.bytes.as_ref())?;
            Some((readable(file, bytes.to_str())?, file))
        })
        .into_group_map();
    let mut indices = placed
        .iter()
        .filter_map(|origin| origin.span.id())
        .unique()
        .filter_map(|file| {
            let source = readable(file, world.files.dependency(file)?.source?.as_ref())?;
            let authored = raws(source).enumerate().map(|(index, raw)| (raw.span(), index)).collect::<FxHashMap<_, _>>();
            Some((file, (authored.len(), authored)))
        })
        .collect::<FxHashMap<_, _>>();
    let names = placed.into_iter().map(move |mut origin| {
        let authored = origin.span.id().and_then(|file| indices.get(&file)?.1.get(&origin.span).map(|&index| BlockId { file, index }));
        origin.file = origin.file.or_else(|| match (authored, files.get(&origin.text).map(Vec::as_slice)) {
            (None, Some(&[file])) => Some(file),
            _ => None,
        });
        let block = match (origin.file, authored) {
            (Some(file), _) => BlockId { file, index: 0 },
            (None, Some(block)) => block,
            (None, None) => {
                let file = origin.span.id().unwrap_or(world.main);
                let (next, _) = indices.entry(file).or_default();
                let index = *next;
                *next += 1;
                BlockId { file, index }
            }
        };
        (block, origin)
    });
    names.unique_by(|(block, _)| *block).sorted_by_cached_key(|(block, _)| (world.name(block.file), block.file.into_raw(), block.index))
}

fn readable<T, E>(file: FileId, value: Result<T, E>) -> Option<T>
where E: Error {
    value.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), ?file, "cannot locate Mermaid source")).ok()
}

pub(super) fn without_bom(text: &str) -> &str { text.strip_prefix(UTF8_BOM).unwrap_or(text) }

// --- [DIAGNOSTICS]

pub(super) fn diagnostic(world: &Project<Sources>, origin: &Origin, error: &RenderError) -> SourceDiagnostic {
    let details = match error {
        RenderError::Parse(diagnostic) => Some(diagnostic.terminal_diagnostic_details()),
        _ => None,
    };
    let lines = details.as_ref().filter(|_| origin.file.is_none()).and_then(|_| {
        let file = origin.span.id()?;
        let source = readable(file, world.source(file))?;
        let node = source.find(origin.span)?;
        node.get().cast::<Raw<'_>>()?;
        let base = node.offset();
        Some(
            node.children()
                .filter(|child| child.get().cast::<Text<'_>>().is_some())
                .scan(0, |offset, line| {
                    let range = line.range();
                    let start = *offset;
                    *offset += range.len() + 1;
                    Some((start, range.start - base..range.end - base))
                })
                .collect::<Vec<_>>(),
        )
    });
    let bom = origin.text.len() - without_bom(&origin.text).len();
    let location = |bounds: Option<SourceSpan>| {
        let offset = |position| position + bom;
        match (origin.file, &lines, bounds) {
            (Some(file), _, bounds) => DiagSpan::from_range(file, bounds.map_or(bom..bom, |span| offset(span.start)..offset(span.end))),
            (None, Some(lines), Some(span)) => {
                let sub_range = project_range(lines, offset(span.start), offset(span.end)).and_then(|range| SubRange::new(range.start, range.end));
                DiagSpan::from_span(origin.span, sub_range)
            }
            _ => origin.span.into(),
        }
    };
    let mut warning = SourceDiagnostic::warning(location(details.as_ref().and_then(|details| details.span)), format!("Mermaid: {error}"));
    details.into_iter().for_each(|details| {
        details.help.into_iter().for_each(|message| warning.hint(message));
        details.related.into_iter().for_each(|related| warning.spanned_hint(related.message, location(Some(related.span))));
    });
    warning
}

fn project_range(lines: &[(usize, Range<usize>)], start: usize, end: usize) -> Option<Range<usize>> {
    let project = |offset: usize| {
        let (base, range) = lines.iter().rev().find(|(line, _)| offset >= *line)?;
        Some(range.start + (offset - base).min(range.len()))
    };
    Some(project(start)?..project(end)?)
}
