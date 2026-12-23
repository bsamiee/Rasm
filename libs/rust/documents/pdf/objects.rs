use std::borrow::Cow;
use std::collections::HashSet;

use hayro_syntax::object::dict::keys::{CONTENTS, D, FILTER, KIDS};
use lopdf::{Dictionary, Object, ObjectId, Stream};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn references(items: &[Object]) -> impl Iterator<Item = ObjectId> {
    items.iter().filter_map(|object| match object {
        Object::Reference(id) => Some(*id),
        _ => None,
    })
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

pub(crate) fn page_content(structure: &lopdf::Document, page: ObjectId) -> Result<Option<Cow<'_, [u8]>>, lopdf::Error> {
    entry(structure, structure.get_dictionary(page)?, CONTENTS)?
        .map(|content| match content {
            Object::Stream(stream) => stream_content(stream),
            _ => {
                let mut bytes = Vec::new();
                content.as_array()?.iter().try_for_each(|value| {
                    let decoded = stream_content(resolved(structure, value)?.as_stream()?)?;
                    bytes.extend_from_slice(&decoded);
                    bytes.push(b'\n');
                    Ok::<_, lopdf::Error>(())
                })?;
                Ok(Cow::Owned(bytes))
            }
        })
        .transpose()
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

pub(crate) fn leaves<'held, T, F>(structure: &'held lopdf::Document, root: &'held Dictionary, list: &[u8], pair: &F) -> Result<Vec<T>, lopdf::Error>
where F: Fn(&'held Object, &'held Object) -> Result<T, lopdf::Error> {
    #[stacksafe::stacksafe]
    fn walked<'held, T, F>(structure: &'held lopdf::Document, node: &'held Dictionary, list: &[u8], pair: &F, path: &mut HashSet<ObjectId>, leaves: &mut Vec<T>) -> Result<(), lopdf::Error>
    where F: Fn(&'held Object, &'held Object) -> Result<T, lopdf::Error> {
        entry(structure, node, list)?
            .map(Object::as_array)
            .transpose()?
            .into_iter()
            .flat_map(|pairs| pairs.as_chunks::<2>().0)
            .try_for_each(|[name, value]| pair(name, value).map(|leaf| leaves.push(leaf)))?;
        entry(structure, node, KIDS)?.map(Object::as_array).transpose()?.into_iter().flatten().try_for_each(|child| {
            let id = child.as_reference()?;
            path.insert(id).ok_or(lopdf::Error::ReferenceCycle(id))?;
            walked(structure, structure.get_dictionary(id)?, list, pair, path, leaves)?;
            path.remove(&id);
            Ok(())
        })
    }

    let mut leaves = Vec::new();
    walked(structure, root, list, pair, &mut HashSet::new(), &mut leaves).map(|()| leaves)
}
