use core::borrow::Borrow;
use core::{iter, mem};
use std::collections::{BTreeSet, HashSet};

use hayro_syntax::object::dict::keys::{ACRO_FORM, ANNOTS, COUNT, KIDS, LANG, MARK_INFO, OCG, OCPROPERTIES, PAGES, PARENT, ROOT, SE, STRUCT_TREE_ROOT, TYPE};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, dictionary};
use nonempty_collections::{IntoNonEmptyIterator, NEVec, NonEmptyIterator};
use pdf_oxide::extractors::PageLabelRange;
use validated::Validated;

use crate::layers::selection::Selection;
use crate::objects::{PDF_2_0, entry, nested, place, references, version};
use crate::prepress::parts::{self, Content, Parts};
use crate::{Document, PdfError, Subject, layers, navigation};

// --- [MODULES] -------------------------------------------------------------------------

mod catalog;
mod forms;
mod placement;
mod tagging;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Part {
    pub document: Document,
    pub pages: Option<NEVec<usize>>,
}

struct Source<'document> {
    structure: &'document lopdf::Document,
    version: &'document str,
    labels: Vec<PageLabelRange>,
    groups: Vec<ObjectId>,
    records: Option<Parts>,
    pages: Vec<ObjectId>,
    sheets: HashSet<ObjectId>,
}

struct Assembly {
    structure: lopdf::Document,
    held: HashSet<ObjectId>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PAGE_SELECTION]

pub fn assemble<I>(parts: I, application: &str) -> Result<Document, PdfError>
where I: IntoNonEmptyIterator<Item: Borrow<Part>> {
    let parts = parts.into_nonempty_iter().collect::<NEVec<_>>();
    let (opening, rest) = parts
        .nonempty_iter()
        .enumerate()
        .map(|(index, part)| {
            let Part { document, pages } = part.borrow();
            let subject = Subject::Part(index);
            match source(document) {
                Validated::Good(source) => Validated::from(selection(&source, pages.as_ref()).map(|chosen| (source, chosen)).map_err(|error| (subject, error))),
                Validated::Fail(failures) => Validated::Fail(subject.located()(failures)),
            }
        })
        .next();
    let read = opening.map2(rest.collect::<Validated<Vec<_>, _>>(), |opening, rest| NEVec::from((opening, rest))).ok()?;
    composed(read.nonempty_iter().map(|(source, chosen)| (source, chosen.as_slice())), application)
}

pub fn split<I>(document: &Document, selections: I, application: &str) -> Result<Vec<Document>, PdfError>
where I: IntoIterator<Item = NEVec<usize>> {
    let whole = source(document).ok().map_err(|failures| failures.into_nonempty_iter().next().0)?;
    selections
        .into_iter()
        .enumerate()
        .map(|(index, pages)| {
            selection(&whole, Some(&pages)).and_then(|chosen| composed(nonempty_collections::iter::once((&whole, chosen.as_slice())), application)).map_err(|error| (Subject::Part(index), error))
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(PdfError::Refused)
}

fn source(document: &Document) -> Validated<Source<'_>, PdfError> {
    match document.structure() {
        Ok(structure) => {
            let pages = structure.page_iter().collect::<Vec<_>>();
            Validated::from(layers::identifiers(structure).and_then(Iterator::collect::<Result<_, _>>).map_err(PdfError::from)).map4(
                Validated::from(navigation::read_labels(structure).map_err(PdfError::from)),
                Validated::from(parts::declared(structure, &pages)),
                Validated::from(version(structure)),
                |groups, labels, records, version| {
                    let sheets = pages.iter().copied().collect();
                    Source { structure, version, labels, groups, records, pages, sheets }
                },
            )
        }
        Err(error) => Validated::fail(error),
    }
}

fn selection(source: &Source<'_>, pages: Option<&NEVec<usize>>) -> Result<Vec<(usize, ObjectId)>, PdfError> {
    let sheets = &source.pages;
    pages.map_or_else(
        || Ok(sheets.iter().copied().enumerate().collect()),
        |chosen| {
            chosen
                .iter()
                .map(|&index| sheets.get(index).map(|&sheet| (index, sheet)).ok_or((Subject::Page(index), PdfError::Page { index, count: sheets.len() })))
                .collect::<Validated<Vec<_>, _>>()
                .ok()
                .map_err(PdfError::Refused)
        },
    )
}

// --- [MERGING]

fn composed<'source>(parts: impl NonEmptyIterator<Item = (&'source Source<'source>, &'source [(usize, ObjectId)])> + Clone, application: &str) -> Result<Document, PdfError> {
    let structured = parts.clone().into_iter().any(|(source, _)| source.records.is_some());
    let required = parts.clone().map(|(source, _)| source.records.as_ref().map_or(source.version, |_| source.version.max(PDF_2_0))).max();
    let mut merged = lopdf::Document::with_version(required);
    let mut pages = Vec::new();
    let mut jobs = Vec::new();
    let mut placed = parts
        .clone()
        .map(|(source, chosen)| {
            let first = jobs.len();
            match &source.records {
                Some(records) => jobs.extend(records.selected(chosen, pages.len())?),
                None if structured && !chosen.is_empty() => jobs.push(Parts { root: parts::Part { content: Content::Pages(pages.len()..pages.len() + chosen.len()), .. }, .. }),
                None => (),
            }
            let placement = placement::append(source, &mut merged, chosen, &mut jobs[first..])?;
            pages.extend_from_slice(&placement.pages);
            Ok::<_, PdfError>(placement)
        })
        .collect::<Result<NEVec<_>, _>>()?;
    let roots = placed.nonempty_iter().map(|placement| placement.trailer.get(ROOT).and_then(Object::as_reference)).collect::<Result<NEVec<_>, _>>()?;
    let mut catalogs = roots.nonempty_iter().map(|&root| merged.get_dictionary_mut(root).map(mem::take)).collect::<Result<NEVec<_>, _>>()?;
    let mut assembly = Assembly { structure: merged, held: placed.iter().flat_map(|placement| placement.originals.iter().copied()).collect() };
    let page_tree = assembly.structure.try_new_object_id()?;
    pages.iter().try_for_each(|&page| assembly.structure.get_dictionary_mut(page).map(|sheet| sheet.set(PARENT, page_tree)))?;
    let kids = pages.iter().copied().map(Object::Reference).collect::<Vec<_>>();
    let count = i64::try_from(kids.len()).map_err(lopdf::Error::from)?;
    assembly.structure.set_object(page_tree, dictionary! { TYPE => Object::Name(PAGES.to_vec()), KIDS => kids, COUNT => count });

    let bookmarks = catalog::merge(&mut assembly, &mut catalogs, placed.as_ref())?;

    let interactive = forms::merge(&mut assembly, catalogs.as_ref())?;
    let structure_root = assembly.structure.try_new_object_id()?;
    let tree = tagging::merge(&mut assembly, catalogs.as_ref(), placed.as_ref(), structure_root)?;
    let tagged = tree.as_ref().map(|(_, elements)| elements);
    bookmarks.into_iter().try_for_each(|id| {
        let item = assembly.structure.get_dictionary(id)?;
        let target = item.as_hashmap().get(SE).map(|value| assembly.structure.dereference(value)).transpose()?;
        let keep = target.is_none_or(|(element, _)| element.zip(tagged).is_some_and(|(element, kept)| kept.contains(&element)));
        (!keep).then(|| assembly.structure.get_dictionary_mut(id).map(|node| node.remove(SE))).transpose()?;
        Ok::<_, lopdf::Error>(())
    })?;

    let complete = tree.is_some() && placed.iter().all(|placement| placement.pages.len() == placement.originals.len());
    let marks = mark_info(&assembly.structure, catalogs.as_ref(), complete)?;
    let languages = catalogs.iter().map(|catalog| entry(&assembly.structure, catalog, LANG)?.map(decode_text_string).transpose()).collect::<Result<Vec<_>, _>>()?;
    let catalog = catalogs.first_mut();
    (!languages.iter().all_equal()).then(|| catalog.remove(LANG));
    [(PAGES, Some(Object::Reference(page_tree))), (ACRO_FORM, interactive.map(Object::Dictionary)), (STRUCT_TREE_ROOT, tree.as_ref().map(|_| Object::Reference(structure_root))), (MARK_INFO, marks)]
        .into_iter()
        .for_each(|(key, value)| place(catalog, key, value));
    iter::zip(roots, catalogs).for_each(|(root, fields)| assembly.structure.set_object(root, fields));
    tree.into_iter().for_each(|(tree, _)| assembly.structure.set_object(structure_root, tree));
    assembly.structure.trailer = mem::take(&mut placed.first_mut().trailer);
    combined(jobs).map(|job| parts::write(&mut assembly.structure, &pages, job)).transpose()?;
    crate::conformance::clear_claims(&mut assembly.structure)?;
    assembly.structure.prune_objects();

    let mut remaining = assembly
        .structure
        .objects
        .iter()
        .filter_map(|(&id, object)| match object {
            Object::Dictionary(fields) if fields.has_type(OCG) => Some(id),
            _ => None,
        })
        .collect::<BTreeSet<_>>();
    let selections = iter::zip(parts.clone(), placed)
        .map(|((source, _), placement)| {
            let groups = placement.groups.into_iter().filter(|(_, id)| remaining.remove(id)).collect();
            Selection { source: source.structure, groups }
        })
        .collect::<Vec<_>>();
    let properties = layers::selection::combine(selections.into_iter(), remaining, Some(application))?;
    place(assembly.structure.catalog_mut()?, OCPROPERTIES, properties.map(Object::Dictionary));

    parts
        .clone()
        .into_iter()
        .any(|(source, _)| !source.labels.is_empty())
        .then(|| {
            let labels = navigation::assembled_labels(parts.into_iter().map(|(source, chosen)| (source.labels.as_slice(), chosen.iter().map(|&(index, _)| index))));
            navigation::write_labels(&mut assembly.structure, pages.len(), &labels)
        })
        .transpose()?;
    Document::from_structure(assembly.structure)
}

fn combined(jobs: Vec<Parts>) -> Option<Parts> {
    let jobs = NEVec::try_from_vec(jobs)?;
    match jobs.iter().as_slice() {
        [_] => Some(jobs.into_nonempty_iter().next().0),
        _ => {
            let record_level = jobs.first().record_level.filter(|_| jobs.iter().map(|job| job.record_level).all_equal()).map(|level| level + 1);
            let names = &jobs.first().level_names;
            let level_names = match names {
                [_, ..] if jobs.iter().all(|job| &job.level_names == names) => iter::once("Document".to_owned()).chain(names.iter().cloned()).collect(),
                _ => Vec::new(),
            };
            let children = jobs.into_nonempty_iter().map(|job| job.root).collect();
            Some(Parts { root: parts::Part { content: Content::Children(children), .. }, record_level, level_names })
        }
    }
}

fn annotations(structure: &lopdf::Document, page: ObjectId) -> Result<impl Iterator<Item = ObjectId>, lopdf::Error> {
    Ok(entry(structure, structure.get_dictionary(page)?, ANNOTS)?.map(Object::as_array).transpose()?.into_iter().flat_map(|items| references(items)))
}

fn mark_info(structure: &lopdf::Document, catalogs: &[Dictionary], complete: bool) -> Result<Option<Object>, lopdf::Error> {
    const MARKED: &[u8] = b"Marked";
    let sources = catalogs.iter().map(|catalog| nested(structure, catalog, &[MARK_INFO])).collect::<Result<Vec<_>, _>>()?;
    let claims = |key| {
        sources.iter().map(move |source| {
            let flag = source.map(|marks| entry(structure, marks, key)).transpose()?.flatten();
            Ok::<_, lopdf::Error>(flag.map(Object::as_bool).transpose()?.unwrap_or_default())
        })
    };
    let mut marks = sources.first().copied().flatten().cloned().unwrap_or_default();
    let marked = claims(MARKED).try_fold(complete, |all, claim| claim.map(|flag| all && flag))?;
    place(&mut marks, MARKED, marked.then_some(Object::Boolean(true)));
    [b"UserProperties".as_slice(), b"Suspects"].into_iter().try_for_each(|key| {
        let found = claims(key).try_fold(false, |any, claim| claim.map(|flag| any || flag))?;
        place(&mut marks, key, found.then_some(Object::Boolean(true)));
        Ok::<_, lopdf::Error>(())
    })?;
    Ok((!marks.is_empty()).then(|| Object::Dictionary(marks)))
}
