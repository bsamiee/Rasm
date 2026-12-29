use core::ptr;
use std::borrow::Cow;

use hayro_syntax::object::dict::keys::{CONTENTS, DECODE_PARMS, DL, F, F_DECODE_PARMS, F_FILTER, FILTER};
use itertools::{Either, Itertools as _};
use lopdf::{Object, ObjectId, Stream};

use super::{graph, resolved};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PAGE_CONTENTS]

pub(crate) fn joined(structure: &lopdf::Document, index: ObjectId) -> Result<Option<Cow<'_, [u8]>>, lopdf::Error> {
    let streams = page(structure, index)?.map(|stream| content(structure, stream?.1));
    streams.process_results(|streams| {
        streams.reduce(|joined, bytes| {
            let mut target = joined.into_owned();
            target.push(b'\n');
            target.extend_from_slice(&bytes);
            Cow::Owned(target)
        })
    })
}

pub(crate) fn page(structure: &lopdf::Document, page: ObjectId) -> Result<impl Iterator<Item = Result<(Option<ObjectId>, &Stream), lopdf::Error>>, lopdf::Error> {
    let contents = structure.get_dictionary(page)?.as_hashmap().get(CONTENTS).map(|value| structure.dereference(value)).transpose()?;
    Ok(match contents {
        None | Some((_, Object::Null)) => Either::Left(None.into_iter()),
        Some((id, Object::Stream(stream))) => Either::Left(Some(Ok((id, stream))).into_iter()),
        Some((_, array)) => Either::Right(array.as_array()?.iter().map(move |item| page_stream(structure, item)).filter_map(Result::transpose)),
    })
}

fn page_stream<'document>(structure: &'document lopdf::Document, item: &'document Object) -> Result<Option<(Option<ObjectId>, &'document Stream)>, lopdf::Error> {
    let (id, object) = structure.dereference(item)?;
    match object {
        Object::Null => Ok(None),
        _ => Ok(Some((id, object.as_stream()?))),
    }
}

// --- [STREAM_CONTENT]

pub(crate) fn replacement(prior: Option<&Stream>, bytes: Vec<u8>) -> Stream {
    let mut stream = Stream::new(prior.map_or_default(|stream| stream.dict.clone()), Vec::new());
    [F, F_FILTER, F_DECODE_PARMS, DL].into_iter().for_each(|key| drop(stream.dict.remove(key)));
    stream.set_plain_content(bytes);
    stream.with_compression(prior.is_some_and(|original| original.allows_compression))
}

pub(crate) fn content<'held>(structure: &lopdf::Document, stream: &'held Stream) -> Result<Cow<'held, [u8]>, lopdf::Error> {
    let raw = stream.dict.as_hashmap().get(FILTER);
    let filter = raw.map(|value| direct(structure, value, 1)).transpose()?.flatten();
    let encoded = match filter.as_ref().or(raw) {
        None | Some(Object::Null) => None,
        Some(Object::Array(names)) if names.is_empty() => None,
        Some(Object::Array(names)) => Some(names.iter().try_for_each(|name| name.as_name().map(|_| ()))),
        Some(name) => Some(name.as_name().map(|_| ())),
    };
    encoded.transpose()?.map_or(Ok(Cow::Borrowed(stream.content.as_slice())), |()| decoded(structure, stream, filter).map(Cow::Owned))
}

fn decoded(structure: &lopdf::Document, stream: &Stream, filter: Option<Object>) -> Result<Vec<u8>, lopdf::Error> {
    let decode_parameters = stream.dict.as_hashmap().get(DECODE_PARMS).map(|value| direct(structure, value, 2)).transpose()?.flatten();
    match (filter, decode_parameters) {
        (None, None) => stream.decompressed_content(),
        (expanded, parameters) => {
            let mut prepared = stream.clone();
            [(FILTER, expanded), (DECODE_PARMS, parameters)].into_iter().filter_map(|(key, value)| Some((key, value?))).for_each(|(key, value)| prepared.dict.set(key, value));
            prepared.decompressed_content()
        }
    }
}

fn direct(structure: &lopdf::Document, raw: &Object, depth: usize) -> Result<Option<Object>, lopdf::Error> {
    let object = resolved(structure, raw)?;
    let expand = |item: &Object| direct(structure, item, depth - 1);
    let revised = match (object, depth) {
        (Object::Array(items), 1..) => graph::changed_array(items, expand)?,
        (Object::Dictionary(fields), 1..) => graph::changed_fields(fields, expand)?.map(Object::Dictionary),
        _ => None,
    };
    Ok(revised.or_else(|| (!ptr::eq(raw, object)).then(|| object.clone())))
}
