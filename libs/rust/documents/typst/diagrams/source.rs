use core::iter;
use std::sync::Arc;

use itertools::Itertools as _;
use merman::RenderError;
use merman::model::SourceSpan;
use rustc_hash::{FxHashMap, FxHashSet};
use typst::World as _;
use typst::diag::{FileResult, SourceDiagnostic};
use typst::foundations::{IntoValue as _, NativeElement as _, Str};
use typst::introspection::Introspector;
use typst::syntax::ast::{AstNode as _, Raw, Text};
use typst::syntax::{DiagSpan, FileId, Source, Span, SyntaxNode};
use typst::text::RawElem;

use super::{BlockId, MERMAID, mermaid_source};
use crate::{Project, Sources};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Snippet {
    pub span: Span,
    pub text: Str,
}

#[derive(Clone, Copy, Eq, PartialEq, Hash)]
pub(super) enum SourceFormat {
    Typst,
    Mermaid,
}

pub(super) struct SourceBlocks {
    pub file: FileId,
    pub format: SourceFormat,
    pub snippets: FileResult<Arc<[Snippet]>>,
}

impl SourceBlocks {
    pub(super) fn snippets(&self) -> &[Snippet] { self.snippets.as_deref().unwrap_or_default() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn snippets(source: &Source) -> Vec<Snippet> {
    let mut remaining = vec![source.root()];
    iter::from_fn(|| {
        let node = remaining.pop()?;
        remaining.extend(node.children().rev());
        Some(node)
    })
        .filter_map(SyntaxNode::cast::<Raw<'_>>)
        .filter(|raw| raw.lang().is_some_and(|lang| lang.get() == MERMAID))
        .map(|raw| Snippet { span: raw.span(), text: raw.lines().map(Text::get).join("\n").into() })
        .collect()
}

pub(super) fn placements(layout: &dyn Introspector) -> impl Iterator<Item = Snippet> + use<> {
    let selector = RawElem::ELEM.where_(iter::once((RawElem::lang.index(), MERMAID.into_value())).collect());
    layout.query(&selector).into_iter().filter_map(|raw| Some(Snippet { span: raw.span(), text: raw.get(RawElem::text.index(), None).ok()?.cast::<Str>().ok()? }))
}

pub(super) fn computed<'source>(
    main: FileId,
    placed: &'source [Snippet],
    authored: &'source [SourceBlocks],
) -> impl Iterator<Item = (BlockId, SourceFormat, &'source Snippet)> {
    let known = authored.iter().flat_map(|source| source.snippets().iter().map(|snippet| (snippet.span, &snippet.text))).collect::<FxHashSet<_>>();
    let mut indices = authored.iter().map(|source| (source.file, source.snippets().len())).collect::<FxHashMap<_, _>>();
    placed
        .iter()
        .filter(move |snippet| !known.contains(&(snippet.span, &snippet.text)) && !known.contains(&(Span::detached(), &snippet.text)))
        .map(move |snippet| {
            let file = snippet.span.id().unwrap_or(main);
            let index = indices.entry(file).or_default();
            let block = BlockId { file, index: *index };
            *index += 1;
            (block, SourceFormat::Typst, snippet)
        })
}

pub(super) fn observed(world: &Project<Sources>) -> impl Iterator<Item = (FileId, SourceFormat)> {
    world.files.parsed()
        .map(|file| (file, SourceFormat::Typst))
        .chain(world.files.ids().filter(|id| id.vpath().extension() == Some("mmd")).map(|file| (file, SourceFormat::Mermaid)))
        .unique_by(|&(file, _)| file)
}

pub(super) fn read(world: &Project<Sources>, file: FileId, format: SourceFormat) -> FileResult<Arc<[Snippet]>> {
    match format {
        SourceFormat::Typst => world.source(file).map(|source| snippets(&source).into()),
        SourceFormat::Mermaid => Ok([Snippet { span: Span::detached(), text: world.file(file)?.to_str()? }].into()),
    }
}

pub(super) fn diagnostic(file: FileId, format: SourceFormat, snippet: &Snippet, error: &RenderError) -> SourceDiagnostic {
    let details = match error {
        RenderError::Parse(diagnostic) => Some(diagnostic.terminal_diagnostic_details()),
        _ => None,
    };
    let location = |bounds: Option<SourceSpan>| match format {
        SourceFormat::Typst => snippet.span.into(),
        SourceFormat::Mermaid => {
            let offset = snippet.text.len() - mermaid_source(snippet.text.as_str()).len();
            DiagSpan::from_range(file, bounds.map_or(offset..offset, |span| span.start + offset..span.end + offset))
        }
    };
    let mut warning = SourceDiagnostic::warning(location(details.as_ref().and_then(|details| details.span)), format!("Mermaid: {error}"));
    details.into_iter().for_each(|details| {
        details.help.into_iter().for_each(|message| warning.hint(message));
        details.related.into_iter().for_each(|related| warning.spanned_hint(related.message, location(Some(related.span))));
    });
    warning
}
