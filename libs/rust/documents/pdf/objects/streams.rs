use core::{iter, ptr};
use std::borrow::Cow;

use hayro_syntax::object::dict::keys::{CONTENTS, DECODE_PARMS, FILTER};
use itertools::Either;
use lopdf::{Object, ObjectId, Stream};

use super::resolved;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn page(structure: &lopdf::Document, page: ObjectId) -> Result<impl Iterator<Item = Result<(Option<ObjectId>, &Stream), lopdf::Error>>, lopdf::Error> {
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

pub(crate) fn joined(structure: &lopdf::Document, index: ObjectId) -> Result<Option<Cow<'_, [u8]>>, lopdf::Error> {
    let mut streams = page(structure, index)?;
    streams.next().transpose()?.map(|(_, first)| {
        let first = content(structure, first)?;
        match streams.next() {
            None => Ok(first),
            Some(next) => {
                let mut bytes = first.into_owned();
                iter::once(next).chain(streams).try_for_each(|stream| {
                    bytes.push(b'\n');
                    bytes.extend_from_slice(&content(structure, stream?.1)?);
                    Ok::<_, lopdf::Error>(())
                })?;
                Ok(Cow::Owned(bytes))
            }
        }
    }).transpose()
}

pub(crate) fn content<'held>(structure: &lopdf::Document, stream: &'held Stream) -> Result<Cow<'held, [u8]>, lopdf::Error> {
    let filter = stream.dict.as_hashmap().get(FILTER);
    let expanded = filter.map(|value| direct(structure, value, 1)).transpose()?.flatten();
    match expanded.as_ref().or(filter) {
        None | Some(Object::Null) => return Ok(Cow::Borrowed(&stream.content)),
        Some(Object::Array(names)) if names.is_empty() => return Ok(Cow::Borrowed(&stream.content)),
        Some(Object::Array(names)) => names.iter().try_for_each(|name| name.as_name().map(|_| ()))?,
        Some(name) => {
            name.as_name()?;
        }
    }
    let parameters = stream.dict.as_hashmap().get(DECODE_PARMS).map(|value| direct(structure, value, 2)).transpose()?.flatten();
    let prepared = match (expanded, parameters) {
        (None, None) => Cow::Borrowed(stream),
        (filter, parameters) => {
            let mut prepared = stream.clone();
            [(FILTER, filter), (DECODE_PARMS, parameters)].into_iter().filter_map(|(key, value)| Some((key, value?)))
                .for_each(|(key, value)| prepared.dict.set(key, value));
            Cow::Owned(prepared)
        }
    };
    prepared.decompressed_content().map(Cow::Owned)
}

fn direct(structure: &lopdf::Document, raw: &Object, depth: usize) -> Result<Option<Object>, lopdf::Error> {
    let value = resolved(structure, raw)?;
    let revised = match (value, depth) {
        (Object::Array(items), 1..) => {
            let edits = items.iter().enumerate().filter_map(|(index, item)| direct(structure, item, depth - 1).map(|value| value.map(|value| (index, value))).transpose())
                .collect::<Result<Vec<_>, _>>()?;
            (!edits.is_empty()).then(|| {
                let mut items = items.clone();
                edits.into_iter().for_each(|(index, value)| items[index] = value);
                Object::Array(items)
            })
        }
        (Object::Dictionary(fields), 1..) => {
            let edits = fields.iter().filter_map(|(key, value)| direct(structure, value, depth - 1).map(|value| value.map(|value| (key.clone(), value))).transpose())
                .collect::<Result<Vec<_>, _>>()?;
            (!edits.is_empty()).then(|| {
                let mut fields = fields.clone();
                fields.as_hashmap_mut().extend(edits);
                Object::Dictionary(fields)
            })
        }
        _ => None,
    };
    Ok(revised.or_else(|| (!ptr::eq(raw, value)).then(|| value.clone())))
}
