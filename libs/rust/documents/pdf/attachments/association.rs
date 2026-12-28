use core::cmp::Reverse;
use core::{iter, ptr};
use std::collections::hash_map::Entry;
use std::collections::{BTreeMap, BTreeSet, HashMap};

use hayro_syntax::object::dict::keys::{AF, AF_RELATIONSHIP, EF, SUBTYPE};
use indexmap::IndexMap;
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, Stream};

use super::{Attachment, BINARY_MEDIA_TYPE, Location, Step, array, reachable, read, remove_orphans, set_array};
use crate::objects::{dictionary, dictionary_mut, nested, place, resolved};
use crate::{Document, PdfError, Scope};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Association<'data> {
    pub scope: Scope,
    pub relationship: Option<&'data [u8]>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LINKING]

pub fn associate<'data>(document: &Document, associations: impl IntoIterator<Item = Association<'data>>, mut select: impl FnMut(&Attachment<'_>) -> bool) -> Result<Document, PdfError> {
    let owners = associations.into_iter().map(|association| association.scope.resolve(document).map(|id| (id, association.relationship))).collect::<Result<BTreeMap<_, _>, _>>()?;
    let selected = read(document)?.into_iter().filter(|attachment| select(attachment)).collect::<Vec<_>>();
    match (owners.is_empty(), selected.as_slice()) {
        (true, _) | (false, []) => Ok(document.clone()),
        (false, selected) => document.rewrite(|structure| Ok(associate_files(document.structure()?, structure, &owners, selected)?)).map(|(document, ())| document),
    }
}

fn associate_files(previous: &lopdf::Document, structure: &mut lopdf::Document, owners: &BTreeMap<ObjectId, Option<&[u8]>>, files: &[Attachment<'_>]) -> Result<(), lopdf::Error> {
    let reachable = structure.traverse_objects(|_| {});
    let mut mapped = HashMap::new();
    let mut variant = |target: &mut lopdf::Document, file: &Attachment<'_>, relationship| {
        let id = match mapped.entry((ptr::from_ref(file.specification), relationship)) {
            Entry::Occupied(held) => *held.get(),
            Entry::Vacant(slot) => *slot.insert(register_variant(target, file, relationship)?),
        };
        Ok::<_, lopdf::Error>(Object::Reference(id))
    };
    owners.iter().try_for_each(|(&owner, &relationship)| {
        let mut revised = files
            .iter()
            .map(|file| {
                let specification = ptr::from_ref(file.specification);
                let replacement = relationship.map(|role| variant(structure, file, role)).transpose()?;
                Ok::<_, lopdf::Error>((specification, replacement))
            })
            .collect::<Result<IndexMap<_, _>, _>>()?;
        let mut items = array(previous, dictionary(previous.get_object(owner)?)?, AF)?
            .iter()
            .map(|item| {
                let pointer = ptr::from_ref(resolved(previous, item)?);
                Ok::<_, lopdf::Error>(revised.get_mut(&pointer).map_or_else(|| Some(item.clone()), Option::take))
            })
            .filter_map(Result::transpose)
            .collect::<Result<Vec<_>, _>>()?;
        items.extend(revised.into_values().flatten());
        set_array(structure, owner, AF, items)
    })?;
    remove_orphans(structure, reachable);
    Ok(())
}

fn register_variant(structure: &mut lopdf::Document, file: &Attachment<'_>, relationship: &[u8]) -> Result<ObjectId, lopdf::Error> {
    let source = file.specification.as_dict()?;
    embed_media_type(structure, source)?;
    match file.id.filter(|_| file.relationship == Some(relationship)) {
        Some(id) => Ok(id),
        None => {
            let mut specification = source.clone();
            specification.set(AF_RELATIONSHIP, Object::Name(relationship.to_vec()));
            structure.try_add_object(specification)
        }
    }
}

fn embed_media_type(structure: &mut lopdf::Document, source: &Dictionary) -> Result<(), lopdf::Error> {
    let embedded = nested(structure, source, &[EF])?
        .into_iter()
        .flat_map(Dictionary::iter)
        .map(|(_, object)| structure.dereference(object))
        .filter_map(|result| {
            result
                .map(|(id, object)| match object {
                    Object::Stream(stream) if !stream.dict.has(SUBTYPE) => id,
                    _ => None,
                })
                .transpose()
        })
        .collect::<Result<BTreeSet<_>, _>>()?;
    embedded.into_iter().try_for_each(|id| {
        structure.get_object_mut(id)?.as_stream_mut()?.dict.set(SUBTYPE, Object::Name(BINARY_MEDIA_TYPE.to_vec()));
        Ok(())
    })
}

// --- [TRAVERSAL]

pub(super) fn gather<'document>(structure: &'document lopdf::Document, bind: &mut impl FnMut(&'document Object, Location<'document>) -> Result<(), lopdf::Error>) -> Result<(), lopdf::Error> {
    let mut ancestry = Vec::new();
    reachable(structure)?
        .try_for_each(|(object, root)| visit(structure, root, &mut ancestry, &mut |path, property, specification| bind(specification, Location::Associated { object, path: path.to_vec(), property })))
}

#[stacksafe::stacksafe]
fn visit<'document, F>(structure: &'document lopdf::Document, object: &'document Object, path: &mut Vec<Step<'document>>, bind: &mut F) -> Result<(), lopdf::Error>
where F: FnMut(&[Step<'document>], &'document [u8], &'document Object) -> Result<(), lopdf::Error> {
    let mut descend = |(step, child)| {
        path.push(step);
        let result = visit(structure, child, path, bind);
        path.pop();
        result
    };
    match object {
        Object::Array(items) => items.iter().enumerate().map(|(index, child)| (Step::Index(index), child)).try_for_each(descend),
        Object::Dictionary(dictionary) | Object::Stream(Stream { dict: dictionary, .. }) => {
            dictionary.iter().map(|(key, child)| (Step::Key(key), child)).try_for_each(&mut descend)?;
            [AF, b"MCAF"].into_iter().try_for_each(|key| array(structure, dictionary, key)?.iter().try_for_each(|specification| bind(path, key, specification)))
        }
        _ => Ok(()),
    }
}

// --- [REVISION]

pub(super) fn edit<'document, 'location, T>(
    previous: &'document lopdf::Document,
    structure: &mut lopdf::Document,
    owners: impl IntoIterator<Item = ((ObjectId, Vec<Step<'location>>, &'location [u8]), T)>,
    change: impl Fn(&T, &'document Object, &Object) -> Option<Object>,
) -> Result<(), lopdf::Error> {
    owners.into_iter().sorted_by_key(|((_, path, _), _)| Reverse(path.len())).try_for_each(|((id, owner, key), edits)| {
        let original = array(previous, at(previous, id, &owner)?, key)?;
        let edited = array(structure, at(structure, id, &owner)?, key)?;
        let kept =
            iter::zip(original, edited).map(|(before, after)| resolved(previous, before).map(|file| change(&edits, file, after))).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
        let revised = owner.iter().try_fold(structure.get_object_mut(id)?, |object, step| match step {
            Step::Key(field) => dictionary_mut(object)?.get_mut(field),
            Step::Index(index) => object.as_array_mut()?.get_mut(*index).ok_or(lopdf::Error::InvalidOffset(*index)),
        })?;
        place(dictionary_mut(revised)?, key, (!kept.is_empty()).then_some(Object::Array(kept)));
        Ok::<_, lopdf::Error>(())
    })
}

fn at<'document>(structure: &'document lopdf::Document, object: ObjectId, path: &[Step<'_>]) -> Result<&'document Dictionary, lopdf::Error> {
    path.iter()
        .try_fold(structure.get_object(object)?, |object, step| match step {
            Step::Key(key) => dictionary(object)?.get(key),
            Step::Index(index) => object.as_array()?.get(*index).ok_or(lopdf::Error::InvalidOffset(*index)),
        })
        .and_then(dictionary)
}
