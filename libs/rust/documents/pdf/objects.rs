use core::iter;
use std::collections::HashSet;

use hayro_syntax::object::dict::keys::{BASE_VERSION, D, EXTENSION_LEVEL, EXTENSIONS, PARENT, RESOURCES, TYPE, VERSION};
use hayro_syntax::page::Page;
use indexmap::IndexMap;
use jiff::Timestamp;
use kurbo::Rect;
use lopdf::{Dictionary, Object, ObjectId};

use crate::PdfError;

// --- [MODULES] -------------------------------------------------------------------------

pub(crate) mod graph;
pub(crate) mod streams;
pub(crate) mod trees;

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const PDF_2_0: &str = "2.0";

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DICTIONARIES]

pub(crate) fn dictionary(object: &Object) -> Result<&Dictionary, lopdf::Error> {
    match object {
        Object::Stream(stream) => Ok(&stream.dict),
        _ => object.as_dict(),
    }
}

pub(crate) fn dictionary_mut(object: &mut Object) -> Result<&mut Dictionary, lopdf::Error> {
    match object {
        Object::Stream(stream) => Ok(&mut stream.dict),
        _ => object.as_dict_mut(),
    }
}

pub(crate) fn entry<'held>(structure: &'held lopdf::Document, holder: &'held Dictionary, key: impl AsRef<[u8]>) -> Result<Option<&'held Object>, lopdf::Error> {
    Ok(holder.as_hashmap().get(key.as_ref()).map(|value| resolved(structure, value)).transpose()?.filter(|value| !value.is_null()))
}

pub(crate) fn decoded<'held, T>(
    structure: &'held lopdf::Document,
    holder: &'held Dictionary,
    key: &[u8],
    decode: impl FnOnce(&'held Object) -> Result<T, lopdf::Error>,
) -> Result<Option<T>, lopdf::Error> {
    entry(structure, holder, key)?.map(decode).transpose()
}

pub(crate) fn listed<'held>(structure: &'held lopdf::Document, holder: &'held Dictionary, key: &[u8]) -> Result<Option<&'held [Object]>, lopdf::Error> {
    decoded(structure, holder, key, |value| value.as_array().map(Vec::as_slice))
}

pub(crate) fn array<'held>(structure: &'held lopdf::Document, holder: &'held Dictionary, key: &[u8]) -> Result<&'held [Object], lopdf::Error> {
    Ok(listed(structure, holder, key)?.unwrap_or_default())
}

pub(crate) fn nested<'held>(structure: &'held lopdf::Document, holder: &'held Dictionary, path: &[&[u8]]) -> Result<Option<&'held Dictionary>, lopdf::Error> {
    path.iter().try_fold(Some(holder), |found, key| found.map_or(Ok(None), |parent| decoded(structure, parent, key, Object::as_dict)))
}

pub(crate) fn place(dictionary: &mut Dictionary, key: &[u8], value: Option<Object>) {
    match value {
        Some(value) => dictionary.set(key, value),
        None => drop(dictionary.remove(key)),
    }
}

pub(crate) fn present<const N: usize>(fields: [(&[u8], Option<Object>); N]) -> impl Iterator<Item = (Vec<u8>, Object)> {
    fields.into_iter().filter_map(|(key, value)| value.map(|value| (key.to_vec(), value)))
}

pub(crate) fn date(timestamp: Timestamp) -> Object { Object::string_literal(timestamp.strftime("D:%Y%m%d%H%M%SZ").to_string()) }

pub(crate) fn rectangle(Rect { x0, y0, x1, y1 }: Rect) -> Vec<Object> { [x0, y0, x1, y1].map(Object::from).into() }

// --- [OBJECT_REFERENCES]

pub(crate) fn reference(holder: &Dictionary, key: &[u8]) -> Result<Option<ObjectId>, lopdf::Error> {
    holder.as_hashmap().get(key).filter(|value| !value.is_null()).map(Object::as_reference).transpose()
}

pub(crate) fn references(items: &[Object]) -> impl Iterator<Item = ObjectId> {
    items.iter().filter_map(|object| match object {
        Object::Reference(id) => Some(*id),
        _ => None,
    })
}

pub(crate) fn resolved<'held>(structure: &'held lopdf::Document, object: &'held Object) -> Result<&'held Object, lopdf::Error> { structure.dereference(object).map(|(_, target)| target) }

pub(crate) fn explicit<'held>(structure: &'held lopdf::Document, value: &'held Object) -> Result<Option<&'held [Object]>, lopdf::Error> {
    match resolved(structure, value)? {
        Object::Array(target) => Ok(Some(target)),
        Object::Dictionary(action) => listed(structure, action, D),
        _ => Ok(None),
    }
}

// --- [VERSIONS_AND_EXTENSIONS]

pub(crate) fn version(structure: &lopdf::Document) -> Result<&str, PdfError> {
    let header = structure.version.as_str();
    let catalog = decoded(structure, structure.catalog()?, VERSION, Object::as_name)?.map(str::from_utf8).transpose()?;
    Ok(catalog.map_or(header, |version| header.max(version)))
}

pub(crate) fn extensions<'document>(sources: impl Iterator<Item = (&'document lopdf::Document, &'document Dictionary)>) -> Result<Option<Object>, lopdf::Error> {
    let mut prefixes = IndexMap::<_, (bool, Vec<Dictionary>)>::new();
    sources.map(|(pdf, catalog)| nested(pdf, catalog, &[EXTENSIONS]).map(|found| found.map(|table| (pdf, table)))).filter_map(Result::transpose).try_for_each(|source| {
        let (pdf, table) = source?;
        table.iter().filter(|(key, _)| key.as_slice() != TYPE).try_for_each(|(key, value)| {
            let (independent, records) = prefixes.entry(key).or_default();
            let values = match resolved(pdf, value)? {
                Object::Array(items) => {
                    *independent = true;
                    items.as_slice()
                }
                item => core::slice::from_ref(item),
            };
            values.iter().try_for_each(|item| merge_extension(pdf, item, *independent, records))
        })
    })?;
    let entries = prefixes
        .into_iter()
        .filter_map(|(key, (independent, declarations))| {
            let mut values = declarations.into_iter().map(Object::Dictionary);
            let value = independent.then(|| Object::Array(values.by_ref().collect())).or_else(|| values.next())?;
            Some((key.clone(), value))
        })
        .collect::<Dictionary>();
    Ok((!entries.is_empty()).then_some(Object::Dictionary(entries)))
}

fn merge_extension(structure: &lopdf::Document, item: &Object, independent: bool, records: &mut Vec<Dictionary>) -> Result<(), lopdf::Error> {
    let declaration = resolved(structure, item)?.as_dict()?.iter().map(|(name, field)| Ok((name.clone(), resolved(structure, field)?.clone()))).collect::<Result<Dictionary, lopdf::Error>>()?;
    match records.first() {
        Some(current) if !independent && level(&declaration)? > level(current)? => records[0] = declaration,
        Some(_) if !independent || records.contains(&declaration) => (),
        _ => records.push(declaration),
    }
    Ok(())
}

fn level(record: &Dictionary) -> Result<(&[u8], i64), lopdf::Error> { Ok((record.get(BASE_VERSION)?.as_name()?, record.get(EXTENSION_LEVEL)?.as_i64()?)) }

// --- [PAGES]

pub(crate) fn page_id(page: &Page<'_>) -> Result<ObjectId, lopdf::Error> {
    let reference = page.raw().obj_id().ok_or(lopdf::Error::ObjectIdMismatch)?;
    Ok((reference.obj_number, u16::try_from(reference.gen_number)?))
}

pub(crate) fn append(prior: &lopdf::Document, delta: &mut lopdf::Document, page: ObjectId, key: &[u8], value: Object) -> Result<(), lopdf::Error> {
    let updated = delta.objects.entry(page).or_try_insert_with(|| prior.get_dictionary(page).cloned().map(Object::Dictionary))?.as_dict_mut()?;
    match updated.as_hashmap_mut().get_mut(key) {
        Some(Object::Array(items)) => items.push(value),
        _ => {
            let mut items = array(prior, updated, key)?.to_vec();
            items.push(value);
            updated.set(key, items);
        }
    }
    Ok(())
}

pub(crate) fn resources(structure: &lopdf::Document, page: ObjectId) -> Result<Option<&Dictionary>, lopdf::Error> {
    let [resources] = inherited(structure, page, [RESOURCES])?;
    resources.map(|value| resolved(structure, value)?.as_dict()).transpose()
}

pub(crate) fn inherited<'held, const N: usize>(structure: &'held lopdf::Document, page: ObjectId, keys: [&[u8]; N]) -> Result<[Option<&'held Object>; N], lopdf::Error> {
    let mut seen = HashSet::new();
    let mut visit = |id, values: [Option<&'held Object>; N]| {
        seen.insert(id).then_some(()).ok_or(lopdf::Error::ReferenceCycle(id))?;
        let node = structure.get_dictionary(id)?;
        let values =
            core::array::from_fn::<_, N, _>(|index| (values[index], keys[index])).try_map(|(found, key)| found.map_or_else(|| inherited_entry(structure, node, key), |value| Ok(Some(value))))?;
        let parent = values.iter().any(Option::is_none).then(|| inherited_entry(structure, node, PARENT)).transpose()?.flatten();
        Ok((values, parent.map(Object::as_reference).transpose()?))
    };
    iter::successors(Some(Ok(([None; N], Some(page)))), |state| match state {
        Ok((values, Some(id))) => Some(visit(*id, *values)),
        _ => None,
    })
    .try_fold([None; N], |_, state| state.map(|(values, _)| values))
}

fn inherited_entry<'document>(structure: &'document lopdf::Document, node: &'document Dictionary, key: &[u8]) -> Result<Option<&'document Object>, lopdf::Error> {
    node.as_hashmap().get(key).map_or(Ok(None), |raw| match resolved(structure, raw) {
        Ok(value) => Ok((!value.is_null()).then_some(raw)),
        Err(lopdf::Error::ObjectNotFound(_)) => Ok(None),
        Err(error) => Err(error),
    })
}
