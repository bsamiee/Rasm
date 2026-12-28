use core::array;
use std::collections::HashSet;

use hayro_syntax::object::dict::keys::{BASE_VERSION, D, EXTENSION_LEVEL, EXTENSIONS, PARENT, RESOURCES, TYPE, VERSION};
use indexmap::IndexMap;
use hayro_syntax::page::Page;
use lopdf::{Dictionary, Object, ObjectId};

use crate::PdfError;

// --- [MODULES] -------------------------------------------------------------------------

pub(crate) mod graph;
pub(crate) mod streams;
pub(crate) mod trees;

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const PDF_2_0: &str = "2.0";

// --- [OPERATIONS] ----------------------------------------------------------------------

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

pub(crate) fn references(items: &[Object]) -> impl Iterator<Item = ObjectId> {
    items.iter().filter_map(|object| match object {
        Object::Reference(id) => Some(*id),
        _ => None,
    })
}

pub(crate) fn version(structure: &lopdf::Document) -> Result<&str, PdfError> {
    let header = structure.version.as_str();
    let catalog = entry(structure, structure.catalog()?, VERSION)?.map(Object::as_name).transpose()?.map(str::from_utf8).transpose()?;
    Ok(catalog.map_or(header, |version| header.max(version)))
}

pub(crate) fn extensions<'a>(sources: impl Iterator<Item = (&'a lopdf::Document, &'a Dictionary)>) -> Result<Option<Object>, lopdf::Error> {
    fn level(record: &Dictionary) -> Result<(&[u8], i64), lopdf::Error> {
        Ok((record.get(BASE_VERSION)?.as_name()?, record.get(EXTENSION_LEVEL)?.as_i64()?))
    }

    let mut prefixes = IndexMap::<_, (bool, Vec<Dictionary>)>::new();
    sources.map(|(pdf, catalog)| nested(pdf, catalog, &[EXTENSIONS]).map(|found| found.map(|table| (pdf, table))))
        .filter_map(Result::transpose).try_for_each(|source| {
            let (pdf, table) = source?;
            table.iter().filter(|(key, _)| key.as_slice() != TYPE).try_for_each(|(key, value)| {
                let (independent, declarations) = prefixes.entry(key).or_default();
                let values = match resolved(pdf, value)? {
                    Object::Array(items) => {
                        *independent = true;
                        items.as_slice()
                    }
                    item => core::slice::from_ref(item),
                };
                values.iter().try_for_each(|item| {
                    let declaration = resolved(pdf, item)?.as_dict()?.iter().map(|(name, field)| {
                        resolved(pdf, field).map(|field| (name.clone(), field.clone()))
                    }).collect::<Result<Dictionary, _>>()?;
                    match declarations.first() {
                        Some(current) if !*independent && level(&declaration)? > level(current)? => declarations[0] = declaration,
                        Some(_) if !*independent || declarations.contains(&declaration) => (),
                        _ => declarations.push(declaration),
                    }
                    Ok::<_, lopdf::Error>(())
                })
            })
        })?;
    let entries = prefixes.into_iter().filter_map(|(key, (independent, declarations))| {
        let mut values = declarations.into_iter().map(Object::Dictionary);
        let value = match independent {
            true => Object::Array(values.collect()),
            false => values.next()?,
        };
        Some((key.clone(), value))
    }).collect::<Dictionary>();
    Ok((!entries.is_empty()).then_some(Object::Dictionary(entries)))
}

pub(crate) fn resources(structure: &lopdf::Document, page: ObjectId) -> Result<Option<&Dictionary>, lopdf::Error> {
    let [resources] = inherited(structure, page, [RESOURCES])?;
    resources.map(|value| resolved(structure, value)?.as_dict()).transpose()
}

pub(crate) fn inherited<'held, const N: usize>(
    structure: &'held lopdf::Document, page: ObjectId, keys: [&[u8]; N],
) -> Result<[Option<&'held Object>; N], lopdf::Error> {
    let mut pending = Some(page);
    let mut seen = HashSet::new();
    let mut values = [None; N];
    while let Some(id) = pending {
        seen.insert(id).then_some(()).ok_or(lopdf::Error::ReferenceCycle(id))?;
        let node = structure.get_dictionary(id)?;
        let is_present = |raw| match resolved(structure, raw) {
            Ok(value) => Ok(!value.is_null()),
            Err(lopdf::Error::ObjectNotFound(_)) => Ok(false),
            Err(error) => Err(error),
        };
        values = array::from_fn::<_, N, _>(|index| (values[index], keys[index])).try_map(|(found, key)| {
            match found {
                Some(value) => Ok::<_, lopdf::Error>(Some(value)),
                None => node.as_hashmap().get(key).map(|raw| is_present(raw).map(|present| present.then_some(raw))).transpose().map(Option::flatten),
            }
        })?;
        pending = values.iter().any(Option::is_none).then(|| {
            node.as_hashmap().get(PARENT).map(|parent| {
                is_present(parent).and_then(|present| present.then(|| parent.as_reference()).transpose())
            }).transpose().map(Option::flatten)
        }).transpose()?.flatten();
    }
    Ok(values)
}

pub(crate) fn resolved<'held>(structure: &'held lopdf::Document, object: &'held Object) -> Result<&'held Object, lopdf::Error> { structure.dereference(object).map(|(_, target)| target) }

pub(crate) fn entry<'held>(structure: &'held lopdf::Document, holder: &'held Dictionary, key: impl AsRef<[u8]>) -> Result<Option<&'held Object>, lopdf::Error> {
    Ok(holder.as_hashmap().get(key.as_ref()).map(|value| resolved(structure, value)).transpose()?.filter(|value| !value.is_null()))
}

pub(crate) fn nested<'held>(structure: &'held lopdf::Document, holder: &'held Dictionary, path: &[&[u8]]) -> Result<Option<&'held Dictionary>, lopdf::Error> {
    path.iter().try_fold(Some(holder), |found, key| found.map(|parent| entry(structure, parent, key)?.map(Object::as_dict).transpose()).transpose().map(Option::flatten))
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

pub(crate) fn page_id(page: &Page<'_>) -> Result<ObjectId, lopdf::Error> {
    let reference = page.raw().obj_id().ok_or(lopdf::Error::ObjectIdMismatch)?;
    Ok((reference.obj_number, u16::try_from(reference.gen_number)?))
}

pub(crate) fn explicit<'held>(structure: &'held lopdf::Document, value: &'held Object) -> Result<Option<&'held [Object]>, lopdf::Error> {
    match resolved(structure, value)? {
        Object::Array(target) => Ok(Some(target)),
        Object::Dictionary(action) => entry(structure, action, D)?.map(|object| object.as_array().map(Vec::as_slice)).transpose(),
        _ => Ok(None),
    }
}

