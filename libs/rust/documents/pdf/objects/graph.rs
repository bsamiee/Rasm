use core::iter;
use std::collections::{BTreeSet, HashSet};

use indexmap::IndexMap;
use lopdf::{Dictionary, Object, ObjectId, Stream};
use smallvec::SmallVec;

use crate::PdfError;

// --- [TYPES] ---------------------------------------------------------------------------

pub(crate) struct Relocation(IndexMap<ObjectId, ObjectId>);

impl Relocation {
    pub(crate) fn reserve(target: &mut lopdf::Document, sources: BTreeSet<ObjectId>) -> Result<Self, lopdf::Error> {
        sources.into_iter().map(|source| target.try_new_object_id().map(|target| (source, target))).collect::<Result<_, _>>().map(Self)
    }

    pub(crate) fn target(&self, source: ObjectId) -> Option<ObjectId> { self.0.get(&source).copied() }

    pub(crate) fn ids(&self) -> impl Iterator<Item = (ObjectId, ObjectId)> + '_ { self.0.iter().map(|(&source, &target)| (source, target)) }

    pub(crate) fn remap(&self, mut object: Object) -> Object {
        self.rewrite(&mut object);
        object
    }

    pub(crate) fn rewrite(&self, object: &mut Object) {
        let mut pending = SmallVec::<_, 8>::new();
        pending.push(object);
        iter::from_fn(|| {
            let node = pending.pop()?;
            Some(match node {
                Object::Reference(source) => {
                    let target = self.target(*source);
                    Some((node, target))
                }
                Object::Array(items) => {
                    pending.extend(items);
                    None
                }
                Object::Dictionary(entries) | Object::Stream(Stream { dict: entries, .. }) => {
                    pending.extend(entries.as_hashmap_mut().values_mut());
                    None
                }
                _ => None,
            })
        })
        .flatten()
        .for_each(|(slot, target)| *slot = target.map_or(Object::Null, Object::Reference));
    }

    pub(crate) fn dictionary(&self, fields: impl IntoIterator<Item = (Vec<u8>, Object)>) -> Dictionary { fields.into_iter().map(|(key, value)| (key, self.remap(value))).collect() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DICTIONARY_EDITS]

#[stacksafe::stacksafe]
pub(crate) fn changed(object: &Object, edit: &mut impl FnMut(&Dictionary) -> Result<Option<Dictionary>, PdfError>) -> Result<Option<Object>, PdfError> {
    let mut dictionary = |fields: &Dictionary| match edit(fields)? {
        Some(replacement) => Ok(Some(replacement)),
        None => changed_fields(fields, |item| changed(item, edit)),
    };
    match object {
        Object::Dictionary(fields) => Ok(dictionary(fields)?.map(Object::Dictionary)),
        Object::Stream(stream) => Ok(dictionary(&stream.dict)?.map(|dict| Object::Stream(Stream { dict, content: stream.content.clone(), ..*stream }))),
        Object::Array(items) => changed_array(items, |item| changed(item, edit)),
        _ => Ok(None),
    }
}

pub(super) fn changed_fields<E>(fields: &Dictionary, mut edit: impl FnMut(&Object) -> Result<Option<Object>, E>) -> Result<Option<Dictionary>, E> {
    let mut replacement = None;
    fields.iter().try_for_each(|(key, item)| {
        edit(item)?.into_iter().for_each(|value| replacement.get_or_insert_with(|| fields.clone()).set(key.as_slice(), value));
        Ok::<_, E>(())
    })?;
    Ok(replacement)
}

pub(super) fn changed_array<E>(items: &[Object], mut edit: impl FnMut(&Object) -> Result<Option<Object>, E>) -> Result<Option<Object>, E> {
    let mut replacement = None;
    items.iter().enumerate().try_for_each(|(position, item)| {
        edit(item)?.into_iter().for_each(|value| replacement.get_or_insert_with(|| items.to_vec())[position] = value);
        Ok::<_, E>(())
    })?;
    Ok(replacement.map(Object::Array))
}

// --- [OBJECT_IMPORTS]

pub(crate) fn import(
    target: &mut lopdf::Document,
    source: &lopdf::Document,
    roots: impl IntoIterator<Item = Object>,
    admit: impl Fn(ObjectId, Option<&Object>) -> Result<bool, lopdf::Error>,
) -> Result<(Vec<Object>, Relocation), lopdf::Error> {
    let roots = roots.into_iter().collect::<Vec<_>>();
    let admitted = reachable(source, &roots, admit)?;
    let relocation = Relocation::reserve(target, admitted)?;
    target.objects.extend(relocation.ids().map(|(id, destination)| (destination, relocation.remap(source.objects[&id].clone()))));
    Ok((roots.into_iter().map(|object| relocation.remap(object)).collect(), relocation))
}

pub(crate) fn reachable<'held>(
    source: &'held lopdf::Document,
    roots: impl IntoIterator<Item = &'held Object>,
    admit: impl Fn(ObjectId, Option<&Object>) -> Result<bool, lopdf::Error>,
) -> Result<BTreeSet<ObjectId>, lopdf::Error> {
    let mut pending = roots.into_iter().collect::<Vec<_>>();
    let mut seen = HashSet::new();
    iter::from_fn(|| {
        Some(match pending.pop()? {
            Object::Reference(id) if seen.insert(*id) => {
                let target = source.objects.get(id);
                admit(*id, target).map(|admitted| {
                    pending.push(admitted.then_some(target).flatten()?);
                    Some(*id)
                })
            }
            Object::Array(items) => {
                pending.extend(items);
                Ok(None)
            }
            Object::Dictionary(entries) | Object::Stream(Stream { dict: entries, .. }) => {
                pending.extend(entries.as_hashmap().values());
                Ok(None)
            }
            _ => Ok(None),
        })
    })
    .filter_map(Result::transpose)
    .collect()
}
