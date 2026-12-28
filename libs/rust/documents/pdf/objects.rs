use core::iter;
use std::borrow::Cow;
use std::collections::{BTreeSet, HashMap};

use hayro_syntax::object::dict::keys::{CONTENTS, D, FILTER, VERSION};
use hayro_syntax::page::Page;
use itertools::Either;
use lopdf::{Dictionary, Object, ObjectId, Stream};

use crate::PdfError;

// --- [MODULES] -------------------------------------------------------------------------

pub(crate) mod trees;

// --- [OPERATIONS] ----------------------------------------------------------------------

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

pub(crate) fn resources(structure: &lopdf::Document, page: ObjectId) -> Result<Option<&Dictionary>, lopdf::Error> {
    let (own, inherited) = structure.get_page_resources(page)?;
    own.map(Ok).or_else(|| inherited.first().map(|&id| structure.get_dictionary(id))).transpose()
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

pub(crate) fn page_streams(structure: &lopdf::Document, page: ObjectId) -> Result<impl Iterator<Item = Result<(Option<ObjectId>, &Stream), lopdf::Error>>, lopdf::Error> {
    let contents = structure.get_dictionary(page)?.as_hashmap().get(CONTENTS).map(|value| structure.dereference(value)).transpose()?;
    Ok(match contents {
        None | Some((_, Object::Null)) => Either::Left(None.into_iter()),
        Some((id, Object::Stream(stream))) => Either::Left(Some(Ok((id, stream))).into_iter()),
        Some((_, array)) => Either::Right(array.as_array()?.iter().filter_map(move |item| match structure.dereference(item) {
            Ok((_, Object::Null)) => None,
            value => Some(value.and_then(|(id, object)| object.as_stream().map(|stream| (id, stream)))),
        })),
    })
}

pub(crate) fn page_content(structure: &lopdf::Document, page: ObjectId) -> Result<Option<Cow<'_, [u8]>>, lopdf::Error> {
    let mut streams = page_streams(structure, page)?;
    streams.next().transpose()?.map(|(_, first)| {
        let first = stream_content(first)?;
        match streams.next() {
            None => Ok(first),
            Some(next) => {
                let mut bytes = first.into_owned();
                iter::once(next).chain(streams).try_for_each(|stream| {
                    bytes.push(b'\n');
                    bytes.extend_from_slice(&stream_content(stream?.1)?);
                    Ok::<_, lopdf::Error>(())
                })?;
                Ok(Cow::Owned(bytes))
            }
        }
    }).transpose()
}

pub(crate) fn page_id(page: &Page<'_>) -> Result<ObjectId, lopdf::Error> {
    let reference = page.raw().obj_id().ok_or(lopdf::Error::ObjectIdMismatch)?;
    Ok((reference.obj_number, u16::try_from(reference.gen_number)?))
}

pub(crate) fn stream_content(stream: &Stream) -> Result<Cow<'_, [u8]>, lopdf::Error> {
    match stream.dict.get(FILTER) {
        Err(lopdf::Error::DictKey(_)) | Ok(Object::Null) => Ok(Cow::Borrowed(&stream.content)),
        Ok(_) => stream.filters().and_then(|_| stream.decompressed_content()).map(Cow::Owned),
        Err(error) => Err(error),
    }
}

pub(crate) fn explicit<'held>(structure: &'held lopdf::Document, value: &'held Object) -> Result<Option<&'held [Object]>, lopdf::Error> {
    match resolved(structure, value)? {
        Object::Array(target) => Ok(Some(target)),
        Object::Dictionary(action) => entry(structure, action, D)?.map(|object| object.as_array().map(Vec::as_slice)).transpose(),
        _ => Ok(None),
    }
}

// --- [OBJECT GRAPHS] -------------------------------------------------------------------

#[stacksafe::stacksafe]
pub(crate) fn shifted(object: &Object, relocated: &impl Fn(&ObjectId) -> Object) -> Object {
    match object {
        Object::Reference(id) => relocated(id),
        Object::Array(items) => Object::Array(items.iter().map(|item| shifted(item, relocated)).collect()),
        Object::Dictionary(held) => Object::Dictionary(shifted_entries(held, relocated)),
        Object::Stream(stream) => Object::Stream(Stream { dict: shifted_entries(&stream.dict, relocated), content: stream.content.clone(), ..*stream }),
        Object::Null | Object::Boolean(_) | Object::Integer(_) | Object::Real(_) | Object::Name(_) | Object::String(..) => object.clone(),
    }
}

fn shifted_entries(entries: &Dictionary, relocated: &impl Fn(&ObjectId) -> Object) -> Dictionary {
    entries.iter().map(|(key, value)| (key.clone(), shifted(value, relocated))).collect()
}

#[stacksafe::stacksafe]
pub(crate) fn walked<F>(structure: &lopdf::Document, object: &Object, admits: &F, found: &mut BTreeSet<ObjectId>)
where F: Fn(ObjectId, &Object) -> bool {
    match object {
        Object::Reference(id) => structure.objects.get(id).filter(|target| admits(*id, target) && found.insert(*id)).into_iter().for_each(|target| walked(structure, target, admits, found)),
        Object::Array(items) => items.iter().for_each(|item| walked(structure, item, admits, found)),
        Object::Dictionary(entries) | Object::Stream(Stream { dict: entries, .. }) => entries.iter().for_each(|(_, value)| walked(structure, value, admits, found)),
        Object::Null | Object::Boolean(_) | Object::Integer(_) | Object::Real(_) | Object::Name(_) | Object::String(..) => (),
    }
}

pub(crate) fn import(
    target: &mut lopdf::Document,
    source: &lopdf::Document,
    roots: impl IntoIterator<Item = Object>,
) -> Result<(Vec<Object>, HashMap<ObjectId, ObjectId>), lopdf::Error> {
    let roots = roots.into_iter().collect::<Vec<_>>();
    let mut found = BTreeSet::new();
    roots.iter().for_each(|object| walked(source, object, &|_, _| true, &mut found));
    let moved = found.into_iter().map(|id| target.try_new_object_id().map(|next| (id, next))).collect::<Result<HashMap<_, _>, _>>()?;
    let relocated = |id: &ObjectId| moved.get(id).copied().map_or(Object::Null, Object::Reference);
    target.objects.extend(moved.iter().map(|(id, &destination)| (destination, shifted(&source.objects[id], &relocated))));
    let remapped = roots.into_iter().map(|root| match root {
        Object::Stream(mut stream) => {
            stream.dict = shifted_entries(&stream.dict, &relocated);
            Object::Stream(stream)
        }
        root => shifted(&root, &relocated),
    }).collect();
    Ok((remapped, moved))
}
