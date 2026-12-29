use core::{iter, mem};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::LazyLock;

use hayro_syntax::object::dict::keys::{COUNT, DEST, DESTS, FIRST, LAST, NAMES, NEXT, OUTLINES, P, PAGE_LABELS, PARENT, PREV, S, ST};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, text_string};
use pdf_oxide::extractors::{PageLabelRange, PageLabelStyle};
use pdf_oxide::object::ObjectRef;
use pdf_oxide::writer::{OutlineBuilder, OutlineDestination, OutlineItem};
use validated::Validated;

use crate::objects::trees::{self, Kind, Leaf, leaves};
use crate::objects::{entry, nested, place, present, resolved};
use crate::{Document, PdfError, Refusal, Subject};

// --- [VALUES] --------------------------------------------------------------------------

static UNCOVERED: LazyLock<PageLabelRange> = LazyLock::new(PageLabelRange::default);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
#[derive_where::derive_where(Default)]
pub struct Navigation<Item = OutlineItem> {
    pub outline: Vec<Item>,
    pub labels: Vec<PageLabelRange>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn read(document: &Document) -> Result<Navigation<pdf_oxide::OutlineItem>, PdfError> {
    let labels = read_labels(document.structure()?)?;
    let outline = document.reader()?.get_outline()?.unwrap_or_default();
    Ok(Navigation { outline, labels })
}

// --- [PAGE_LABELS]

pub(crate) fn read_labels(structure: &lopdf::Document) -> Result<Vec<PageLabelRange>, lopdf::Error> {
    let style = |name: &[u8]| {
        [PageLabelStyle::Decimal, PageLabelStyle::RomanUpper, PageLabelStyle::RomanLower, PageLabelStyle::AlphaUpper, PageLabelStyle::AlphaLower]
            .into_iter()
            .find(|kind| kind.to_name().map(str::as_bytes) == Some(name))
            .ok_or_else(|| lopdf::Error::Syntax(format!("unknown page label style /{}", String::from_utf8_lossy(name))))
    };
    leaves(structure, structure.catalog()?.as_hashmap().get(PAGE_LABELS), Kind::Numbers)
        .map(|leaf| {
            let Leaf { key, value, .. } = leaf?;
            let page = usize::try_from(key.as_i64()?)?;
            let settings = resolved(structure, value)?.as_dict()?;
            Ok(PageLabelRange {
                start_page: page,
                style: entry(structure, settings, S)?.map(|kind| style(kind.as_name()?)).transpose()?.unwrap_or(PageLabelStyle::None),
                prefix: entry(structure, settings, P)?.map(decode_text_string).transpose()?,
                start_value: entry(structure, settings, ST)?.map(Object::as_i64).transpose()?.map(u64::try_from).transpose()?.unwrap_or_else(|| UNCOVERED.start_value),
            })
        })
        .process_results(|ranges| ranges.sorted_by_key(|range| range.start_page).collect())
}

#[must_use]
pub fn label(labels: &[PageLabelRange], page: usize) -> Option<String> {
    labels.first()?;
    let range = labels.iter().filter(|range| range.start_page <= page).max_by_key(|range| range.start_page).unwrap_or(&UNCOVERED);
    formatted(range, page)
}

fn formatted(range: &PageLabelRange, page: usize) -> Option<String> { (numbered(range, page)? > 0).then(|| range.format_label(page)) }

fn numbered(range: &PageLabelRange, page: usize) -> Option<u64> {
    match range.style {
        PageLabelStyle::None => Some(UNCOVERED.start_value),
        _ => range.start_value.checked_add(u64::try_from(page.checked_sub(range.start_page)?).ok()?),
    }
}

fn indexed_labels(labels: &[PageLabelRange]) -> BTreeMap<usize, &PageLabelRange> { iter::chain(labels.first().map(|_first| &*UNCOVERED), labels).map(|range| (range.start_page, range)).collect() }

pub(crate) fn assembled_labels<'part, I, P>(parts: I) -> Vec<PageLabelRange>
where
    I: IntoIterator<Item = (&'part [PageLabelRange], P)>,
    P: ExactSizeIterator<Item = usize>,
{
    parts
        .into_iter()
        .scan(0_usize, |offset, (labels, pages)| {
            let start = *offset;
            *offset += pages.len();
            Some((indexed_labels(labels), iter::zip(pages, start..*offset)))
        })
        .flat_map(|(ranges, pages)| {
            pages.map(move |(source, target)| {
                let (range, page) = ranges.range(..=source).next_back().map_or((&*UNCOVERED, target), |(_, &range)| (range, source));
                match numbered(range, page) {
                    Some(value) => (target, range.style, range.prefix.as_ref(), value),
                    None => (target, PageLabelStyle::None, None, UNCOVERED.start_value),
                }
            })
        })
        .dedup_by(|&(start, style, prefix, value), &(page, next_style, next_prefix, next)| {
            style == next_style && prefix == next_prefix && (style == PageLabelStyle::None || u64::try_from(page - start).ok().and_then(|offset| value.checked_add(offset)) == Some(next))
        })
        .map(|(start_page, style, prefix, start_value)| PageLabelRange { start_page, style, prefix: prefix.cloned(), start_value })
        .collect()
}

pub(crate) fn write_labels<'page>(structure: &mut lopdf::Document, page_count: usize, labels: &'page [PageLabelRange]) -> Result<BTreeMap<usize, &'page PageLabelRange>, PdfError> {
    labels
        .iter()
        .map(|range| match (range.start_page, range.start_value) {
            (index, _) if index >= page_count => Err((Subject::Page(index), PdfError::Page { index, count: page_count })),
            (index, 0) if range.style != PageLabelStyle::None => Err((Subject::Page(index), PdfError::Numbering(index))),
            _ => Ok(()),
        })
        .collect::<Validated<(), _>>()
        .ok()?;
    let ranges = indexed_labels(labels);
    let entries = ranges
        .iter()
        .map(|(&page, range)| {
            let key = i64::try_from(page)?;
            let start = (range.style != PageLabelStyle::None && range.start_value != UNCOVERED.start_value).then(|| i64::try_from(range.start_value).map(Object::from)).transpose()?;
            Ok::<_, lopdf::Error>((key, Object::Dictionary(present([(S, range.style.to_name().map(Object::from)), (P, range.prefix.as_deref().map(text_string)), (ST, start)]).collect())))
        })
        .collect::<Result<Vec<_>, _>>()?;
    (!entries.is_empty()).then(|| structure.catalog_mut().map(|catalog| catalog.set(PAGE_LABELS, trees::numbers(Dictionary::new(), entries)))).transpose()?;
    Ok(ranges)
}

// --- [OUTLINES_AND_DESTINATIONS]

pub(crate) fn write(structure: &mut lopdf::Document, pages: &[ObjectId], navigation: &Navigation) -> Result<(), PdfError> {
    let ranges = write_labels(structure, pages.len(), &navigation.labels)?;
    let labeled = pages
        .iter()
        .enumerate()
        .filter_map(|(page, &id)| ranges.range(..=page).next_back().and_then(|(_, range)| formatted(range, page)).filter(|name| !name.is_empty()).map(|name| (name, Some(id))))
        .into_grouping_map()
        .reduce(|_, _, _| None);

    let destination = |page: ObjectId| Object::Array(vec![page.into(), "XYZ".into(), Object::Null, Object::Null, Object::Null]);
    let catalog = structure.catalog()?;
    let mut directory = nested(structure, catalog, &[NAMES])?.cloned().unwrap_or_default();
    let held = pages.iter().copied().collect::<BTreeSet<_>>();
    let opened = |(name, value): (Vec<u8>, &Object)| {
        crate::objects::explicit(structure, value).map(|target| matches!(target.and_then(|items| items.first()), Some(Object::Reference(page)) if held.contains(page)).then(|| (name, value.clone())))
    };
    let legacy =
        nested(structure, catalog, &[DESTS])?.into_iter().flat_map(Dictionary::iter).filter_map(|(name, value)| opened((name.clone(), value)).transpose()).collect::<Result<Dictionary, _>>()?;
    let mut destinations = leaves(structure, directory.as_hashmap().get(DESTS), Kind::Names)
        .filter_map(|leaf| leaf.and_then(|Leaf { key, value, .. }| opened((key.as_str()?.to_vec(), value))).transpose())
        .collect::<Result<BTreeMap<_, _>, _>>()?;

    let explicit = |name: &str, encoded: &[u8]| {
        [encoded, name.as_bytes()]
            .into_iter()
            .find_map(|key| destinations.get_key_value(key).map(|(key, _)| Object::string_literal(key.clone())))
            .or_else(|| legacy.has(name.as_bytes()).then(|| Object::Name(name.as_bytes().to_vec())))
    };
    let named_target = |name: &str, title: &str| {
        let encoded = text_string(name);
        match (explicit(name, encoded.as_str()?), labeled.get(name)) {
            (Some(target), _) => Ok(target),
            (None, Some(Some(_))) => Ok(encoded),
            (None, Some(None)) => Err(Refusal::Label.named(title)),
            (None, None) => Err(Refusal::Destination.named(title)),
        }
    };

    let inspect = |item: &OutlineItem| {
        match &item.destination {
            OutlineDestination::Page(index) | OutlineDestination::PageFit { page: index, .. } => pages.get(*index).map(|_| ()).ok_or_else(|| Refusal::Destination.named(item.title.as_str())),
            OutlineDestination::Named(name) => named_target(name, &item.title).map(|_| ()),
            OutlineDestination::Uri(_) => Ok(()),
        }?;
        item.structure_element.map(|reference| structure.get_dictionary((reference.id, reference.r#gen))).transpose()?;
        Ok(())
    };
    let size = outline_size(&navigation.outline, &inspect).map_err(Subject::Outline.located()).ok()?;
    let translate = |(id, object)| {
        let mut node = native(object);
        let item = node.as_dict_mut()?;
        let key = item.as_hashmap().get(DEST).filter(|target| matches!(target, Object::String(..)));
        key.map(decode_text_string).transpose()?.into_iter().try_for_each(|name| {
            item.set(DEST, named_target(&name, &name)?);
            Ok::<_, PdfError>(())
        })?;
        Ok::<_, PdfError>(((id, 0), node))
    };

    let built = (size > 0)
        .then(|| {
            let start = structure.max_id.checked_add(1).ok_or(lopdf::Error::ObjectIdOverflow)?;
            start.checked_add(u32::try_from(size).map_err(lopdf::Error::from)?.checked_add(1).ok_or(lopdf::Error::ObjectIdOverflow)?).ok_or(lopdf::Error::ObjectIdOverflow)?;
            let references = pages.iter().map(|&(object, generation)| ObjectRef::new(object, generation)).collect::<Vec<_>>();
            let mut outline = OutlineBuilder::new();
            navigation.outline.iter().cloned().for_each(|item| {
                outline.add_item(item);
            });
            Ok::<_, lopdf::Error>(outline.build(&references, start))
        })
        .transpose()?
        .flatten();
    let imported = built
        .map(|outline| {
            let objects = outline.objects.into_iter().map(translate).collect::<Result<Vec<_>, _>>()?;
            structure.max_id = outline.next_obj_id - 1;
            structure.objects.extend(objects);
            Ok::<_, PdfError>((outline.root_ref.id, outline.root_ref.r#gen))
        })
        .transpose()?;

    let generated = labeled
        .into_iter()
        .filter_map(|(name, page)| Some((name, page?)))
        .map(|(name, page)| {
            let key = mem::take(text_string(&name).as_str_mut()?);
            Ok::<_, lopdf::Error>(explicit(&name, &key).is_none().then(|| (key, destination(page))))
        })
        .filter_map(Result::transpose)
        .collect::<Result<Vec<_>, _>>()?;
    destinations.extend(generated);
    place(&mut directory, DESTS, trees::names(Dictionary::new(), destinations));
    let written = structure.catalog_mut()?;
    imported.into_iter().for_each(|root| written.set(OUTLINES, root));
    [(NAMES, Some(directory).filter(|names| !names.is_empty()).map(Object::from)), (DESTS, (!legacy.is_empty()).then(|| legacy.into()))]
        .into_iter()
        .for_each(|(key, value)| place(written, key, value));
    Ok(())
}

pub(crate) fn linked(structure: &mut lopdf::Document, siblings: &[(ObjectId, i64)], parent: ObjectId) -> Result<(i64, [(&'static [u8], Option<Object>); 3]), lopdf::Error> {
    let count = siblings.iter().enumerate().try_fold(0_i64, |count, (index, &(id, descendants))| {
        let item = structure.get_dictionary_mut(id)?;
        [
            (PARENT, Some(parent.into())),
            (PREV, index.checked_sub(1).and_then(|before| siblings.get(before)).map(|&(previous_id, _)| previous_id.into())),
            (NEXT, siblings.get(index + 1).map(|&(next_id, _)| next_id.into())),
        ]
        .into_iter()
        .for_each(|(key, value)| place(item, key, value));
        Ok::<_, lopdf::Error>(count + descendants.max(0) + 1)
    })?;
    let [first, last] = [siblings.first(), siblings.last()].map(|item| item.map(|&(id, _)| id.into()));
    Ok((count, [(FIRST, first), (LAST, last), (COUNT, (count != 0).then(|| count.into()))]))
}

#[stacksafe::stacksafe]
fn outline_size(items: &[OutlineItem], inspect: &impl Fn(&OutlineItem) -> Result<(), PdfError>) -> Validated<usize, PdfError> {
    items.iter().fold(Validated::Good(0), |total, item| total.map2(Validated::from(inspect(item)).map2(outline_size(&item.children, inspect), |(), size| size + 1), usize::saturating_add))
}

#[stacksafe::stacksafe]
fn native(object: pdf_oxide::object::Object) -> Object {
    use pdf_oxide::object::Object::{Array, Boolean, Dictionary, Integer, Name, Null, Real, Reference, Stream, String};

    let entries = |fields: std::collections::HashMap<std::string::String, pdf_oxide::object::Object>| {
        fields.into_iter().sorted_unstable_by(|(left, _), (right, _)| left.cmp(right)).map(|(key, value)| (key.into_bytes(), native(value))).collect()
    };
    match object {
        Null => Object::Null,
        Boolean(value) => Object::Boolean(value),
        Integer(value) => Object::Integer(value),
        Real(value) => Object::Real(value),
        String(value) => Object::string_literal(value),
        Name(name) => Object::Name(name.into_bytes()),
        Array(items) => Object::Array(items.into_iter().map(native).collect()),
        Dictionary(fields) => Object::Dictionary(entries(fields)),
        Stream { dict, data } => Object::Stream(lopdf::Stream::new(entries(dict), data.to_vec())),
        Reference(reference) => Object::Reference((reference.id, reference.r#gen)),
    }
}
