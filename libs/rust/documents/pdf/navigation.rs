use core::iter;
use core::num::NonZero;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, LazyLock};

use hayro_syntax::object::dict::keys::{COUNT, DEST, DESTS, FIRST, LAST, NAMES, NEXT, NUMS, OUTLINES, P, PAGE_LABELS, PARENT, PREV, S, ST, TITLE, TYPE};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, dictionary, text_string};
use pdf_oxide::extractors::{PageLabelExtractor, PageLabelRange, PageLabelStyle};
use pdf_oxide::{Destination, OutlineItem};
use validated::Validated;

use crate::objects::{place, present};
use crate::{Document, PdfError, Refusal, Subject};

// --- [VALUES] --------------------------------------------------------------------------

static UNCOVERED: LazyLock<PageLabelRange> = LazyLock::new(PageLabelRange::default);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default)]
pub struct Navigation {
    pub outline: Vec<OutlineItem> = Vec::new(),
    pub labels: Vec<PageLabelRange> = Vec::new(),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

pub fn read(document: &Document) -> Result<Navigation, PdfError> {
    let engine = document.engine()?;
    engine.get_outline().and_then(|outline| PageLabelExtractor::extract(&engine).map(|labels| Navigation { outline: outline.unwrap_or_default(), labels })).map_err(PdfError::from)
}

#[must_use]
pub fn label(labels: &[PageLabelRange], page: usize) -> Option<String> {
    let range = labels.first().map(|_first| labels.iter().filter(|range| range.start_page <= page).max_by_key(|range| range.start_page).unwrap_or(&UNCOVERED))?;
    formatted(range, page)
}

fn formatted(range: &PageLabelRange, page: usize) -> Option<String> {
    const LETTERS: NonZero<u32> = NonZero::new(26).unwrap();
    let number = numbered(range, page)?;
    match range.style {
        PageLabelStyle::AlphaUpper | PageLabelStyle::AlphaLower => {
            let position = number.checked_sub(1)?;
            let letter = PageLabelRange::new(page).with_style(range.style).with_start_value(position % LETTERS + 1).format_label(page);
            let repeats = position / LETTERS;
            Some(iter::chain(range.prefix.as_deref(), iter::repeat_n(letter.as_str(), usize::try_from(repeats + 1).ok()?)).collect())
        }
        PageLabelStyle::Decimal | PageLabelStyle::RomanUpper | PageLabelStyle::RomanLower | PageLabelStyle::None => Some(range.format_label(page)),
    }
}

fn numbered(range: &PageLabelRange, page: usize) -> Option<u32> { range.start_value.checked_add(u32::try_from(page.checked_sub(range.start_page)?).ok()?) }

fn indexed_labels(labels: &[PageLabelRange]) -> BTreeMap<usize, &PageLabelRange> { iter::chain(labels.first().map(|_first| &*UNCOVERED), labels).map(|range| (range.start_page, range)).collect() }

// --- [REMAPPING]

#[must_use]
pub(crate) fn assembled<'part, I, P>(parts: I) -> Navigation
where
    I: IntoIterator<Item = (&'part Navigation, P)>,
    P: ExactSizeIterator<Item = usize> + Clone,
{
    let placed = parts
        .into_iter()
        .scan(0_usize, |offset, (navigation, pages)| {
            let start = *offset;
            *offset = start + pages.len();
            Some((navigation, iter::zip(pages, start..*offset)))
        })
        .collect::<Vec<_>>();

    let numbering = placed.iter().flat_map(|(navigation, pages)| {
        let ranges = indexed_labels(&navigation.labels);
        pages.clone().map(move |(source, target)| {
            let (range, page) = ranges.range(..=source).next_back().map_or((&*UNCOVERED, target), |(_, &range)| (range, source));
            numbered(range, page).map_or_else(
                || PageLabelRange::new(target).with_style(PageLabelStyle::None),
                |start_value| PageLabelRange { start_page: target, style: range.style, prefix: range.prefix.clone(), start_value },
            )
        })
    });

    Navigation {
        outline: placed
            .iter()
            .flat_map(|(navigation, pages)| {
                let sources = pages.clone().into_grouping_map().min();
                map_outline(&navigation.outline, &mut |item, children| {
                    let children = children.into_iter().flatten().collect::<Vec<_>>();
                    let dest = match &item.dest {
                        Some(Destination::PageIndex(source)) => sources.get(source).copied().map(Destination::PageIndex),
                        Some(Destination::Named(_)) | None => None,
                    };
                    (dest.is_some() || !children.is_empty()).then(|| OutlineItem { title: item.title.clone(), dest, children })
                })
                .into_iter()
                .flatten()
            })
            .collect(),
        labels: match placed.iter().find(|(navigation, _)| !navigation.labels.is_empty()) {
            None => Vec::new(),
            Some(_) => numbering
                .map(|range| {
                    let last = range.start_value;
                    (range, last)
                })
                .coalesce(|(earlier, last), (later, end)| match earlier {
                    earlier if earlier.style == later.style && earlier.prefix == later.prefix && (earlier.style == PageLabelStyle::None || last.checked_add(1) == Some(later.start_value)) =>
                        Ok((earlier, end)),
                    earlier => Err(((earlier, last), (later, end))),
                })
                .map(|(range, _)| range)
                .collect(),
        },
    }
}

#[stacksafe::stacksafe]
fn map_outline<T, F>(items: &[OutlineItem], map: &mut F) -> Vec<T>
where F: FnMut(&OutlineItem, Vec<T>) -> T {
    items
        .iter()
        .map(|item| {
            let children = map_outline(&item.children, map);
            map(item, children)
        })
        .collect()
}

// --- [WRITING]

pub(crate) fn write(structure: &mut lopdf::Document, pages: &[ObjectId], navigation: &Navigation) -> Result<(), PdfError> {
    fn linked(structure: &mut lopdf::Document, siblings: &[(ObjectId, i64)], parent: ObjectId) -> Result<(i64, [(&'static [u8], Option<Object>); 3]), lopdf::Error> {
        let count = siblings.iter().enumerate().try_fold(0_i64, |count, (index, &(id, descendants))| {
            structure.get_dictionary_mut(id)?.as_hashmap_mut().extend(present([
                (PARENT, Some(parent.into())),
                (PREV, index.checked_sub(1).and_then(|before| siblings.get(before)).map(|&(previous_id, _)| previous_id.into())),
                (NEXT, siblings.get(index + 1).map(|&(next_id, _)| next_id.into())),
            ]));
            Ok::<_, lopdf::Error>(count + descendants + 1)
        })?;
        let ends = siblings.first().zip(siblings.last());
        Ok((count, [(FIRST, ends.map(|(&(first, _), _)| first.into())), (LAST, ends.map(|(_, &(last, _))| last.into())), (COUNT, ends.map(|_ends| count.into()))]))
    }

    navigation
        .labels
        .iter()
        .map(|range| match (range.start_page, range.start_value) {
            (index, _) if index >= pages.len() => Err((Subject::Page(index), PdfError::Page { index, count: pages.len() })),
            (index, 0) => Err((Subject::Page(index), PdfError::Numbering(index))),
            _ => Ok(()),
        })
        .collect::<Validated<(), _>>()
        .ok()?;
    let ranges = indexed_labels(&navigation.labels);
    let labeled = pages
        .iter()
        .enumerate()
        .filter_map(|(page, &id)| ranges.range(..=page).next_back().and_then(|(_, range)| formatted(range, page)).filter(|name| !name.is_empty()).map(|name| (name.into_bytes(), Some(id))))
        .into_grouping_map()
        .reduce(|_, _, _| None);

    let destination = |page: ObjectId| Object::Array(vec![page.into(), "XYZ".into(), Object::Null, Object::Null, Object::Null]);
    let catalog = structure.catalog()?;
    let prior = catalog.get(OUTLINES).and_then(Object::as_reference).ok();
    let mut directory = crate::objects::nested(structure, catalog, &[NAMES])?.cloned().unwrap_or_default();
    let held = pages.iter().copied().collect::<BTreeSet<_>>();
    let opened = |(name, value): (Vec<u8>, &Object)| {
        crate::objects::explicit(structure, value)
            .map(|target| matches!(target.and_then(|items| items.first()), Some(Object::Reference(page)) if held.contains(page)).then(|| (name, value.clone())))
            .transpose()
    };
    let legacy =
        crate::objects::nested(structure, catalog, &[DESTS])?.into_iter().flat_map(Dictionary::iter).filter_map(|(name, value)| opened((name.clone(), value))).collect::<Result<Dictionary, _>>()?;
    let named = crate::objects::nested(structure, &directory, &[DESTS])?
        .map(|tree| crate::objects::leaves(structure, tree, NAMES, &|name, value| name.as_str().map(|name| (name.to_vec(), value))))
        .transpose()?;
    let mut destinations = labeled.iter().filter_map(|(name, &page)| page.map(|page| (name.clone(), destination(page)))).collect::<BTreeMap<_, _>>();
    named.into_iter().flatten().filter_map(opened).try_for_each(|entry| {
        let (name, target) = entry?;
        destinations.insert(name, target);
        Ok::<_, lopdf::Error>(())
    })?;

    let target = |item: &OutlineItem, dest: &Destination| match dest {
        Destination::PageIndex(index) => pages.get(*index).map(|&page| destination(page)).ok_or_else(|| PdfError::Named { name: Arc::from(item.title.as_str()), refusal: Refusal::Destination }),
        Destination::Named(name) => match (destinations.contains_key(name.as_bytes()), legacy.has(name.as_bytes()), labeled.contains_key(name.as_bytes())) {
            (true, ..) => Ok(Object::string_literal(name.as_str())),
            (false, true, _) => Ok(Object::Name(name.as_bytes().to_vec())),
            (false, false, true) => Err(PdfError::Named { name: Arc::from(name.as_str()), refusal: Refusal::Label }),
            (false, false, false) => Err(PdfError::Named { name: Arc::from(item.title.as_str()), refusal: Refusal::Destination }),
        },
    };
    let outline = map_outline(&navigation.outline, &mut |item, children| match Validated::from(item.dest.as_ref().map(|dest| target(item, dest)).transpose())
        .map2(children.into_iter().collect::<Validated<Vec<_>, _>>(), |dest, children| (dest, children))
    {
        Validated::Good((dest, children)) => Validated::from(
            structure
                .try_new_object_id()
                .and_then(|id| {
                    let (count, [first, last, total]) = linked(structure, &children, id)?;
                    structure.set_object(id, present([(TITLE, Some(text_string(&item.title))), first, last, total, (DEST, dest)]).collect::<Dictionary>());
                    Ok((id, count))
                })
                .map_err(PdfError::from),
        ),
        Validated::Fail(errors) => Validated::Fail(errors),
    })
    .into_iter()
    .collect::<Validated<Vec<_>, _>>()
    .map_err(Subject::Outline.located())
    .ok()?;

    let nums = ranges
        .into_iter()
        .map(|(page, range)| {
            let key = i64::try_from(page).map_err(lopdf::Error::from)?;
            Ok::<_, lopdf::Error>([
                Object::Integer(key),
                Object::Dictionary(present([(S, range.style.to_name().map(Object::from)), (P, range.prefix.as_deref().map(text_string)), (ST, Some(range.start_value.into()))]).collect()),
            ])
        })
        .process_results(|pairs| pairs.flatten().collect::<Vec<_>>())?;

    place(
        &mut directory,
        DESTS,
        (!destinations.is_empty()).then(|| dictionary! { NAMES => destinations.into_iter().flat_map(|(name, dest)| [Object::string_literal(name), dest]).collect::<Vec<_>>() }.into()),
    );
    let root = match (prior, outline.as_slice()) {
        (Some(root), _) => Some(root),
        (None, [_, ..]) => Some(structure.try_new_object_id()?),
        (None, []) => None,
    };
    root.map(|root| {
        let (_, [first, last, total]) = linked(structure, &outline, root)?;
        structure.set_object(root, present([(TYPE, Some(Object::Name(OUTLINES.to_vec()))), first, last, total]).collect::<Dictionary>());
        Ok::<_, lopdf::Error>(())
    })
    .transpose()?;
    let written = structure.catalog_mut()?;
    [
        (OUTLINES, root.map(Object::Reference)),
        (PAGE_LABELS, (!nums.is_empty()).then(|| dictionary! { NUMS => nums }.into())),
        (NAMES, Some(directory).filter(|names| !names.is_empty()).map(Object::from)),
        (DESTS, (!legacy.is_empty()).then(|| legacy.into())),
    ]
    .into_iter()
    .for_each(|(key, value)| place(written, key, value));
    Ok(())
}
