use core::cmp::Reverse;
use core::ptr;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use hayro_syntax::object::dict::keys::{AF, AF_RELATIONSHIP, EF, SUBTYPE};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, Stream};

use super::{Attachment, BINARY_MEDIA_TYPE, Location, Step, array, reachable, read, remove_orphans, set_array};
use crate::objects::{dictionary, dictionary_mut, nested, place};
use crate::{Document, PdfError, Scope};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Association<'data> {
    pub scope: Scope,
    pub relationship: Option<&'data [u8]>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn associate<'data>(document: &Document, associations: impl IntoIterator<Item = Association<'data>>, mut select: impl FnMut(&Attachment<'_>) -> bool) -> Result<Document, PdfError> {
    let owners = associations.into_iter().map(|association| association.scope.resolve(document).map(|id| (id, association.relationship))).collect::<Result<BTreeMap<_, _>, _>>()?;
    let selected = read(document)?.into_iter().filter(|attachment| select(attachment)).collect::<Vec<_>>();
    match (owners.is_empty(), selected.as_slice()) {
        (true, _) | (false, []) => Ok(document.clone()),
        (false, selected) => document.rewrite(|structure| Ok(associate_files(document.structure()?, structure, &owners, selected)?)).map(|(document, ())| document),
    }
}

pub(super) fn gather<'document>(structure: &'document lopdf::Document, bind: &mut impl FnMut(&'document Object, Location<'document>) -> Result<(), lopdf::Error>) -> Result<(), lopdf::Error> {
    let mut path = Vec::new();
    reachable(structure)?.try_for_each(|(object, root)| visit(structure, root, &mut path, &mut |path, property, specification| {
        bind(specification, Location::Associated { object, path: path.to_vec(), property })
    }))
}

pub(super) fn detach<'document>(
    previous: &'document lopdf::Document,
    structure: &mut lopdf::Document,
    owners: impl IntoIterator<Item = (ObjectId, Vec<Step<'document>>, &'document [u8])>,
    keep: impl Fn(&'document Object) -> Result<bool, lopdf::Error>,
) -> Result<(), lopdf::Error> {
    owners.into_iter().sorted_by_key(|(_, path, _)| Reverse(path.len())).try_for_each(|(id, owner, key)| {
        let original = array(previous, at(previous, id, &owner)?, key)?;
        let edited = array(structure, at(structure, id, &owner)?, key)?;
        let kept = original.iter().map(&keep).zip(edited).map(|(kept, after)| match kept? {
            true => Ok(Some(after.clone())),
            false => Ok(None),
        })
            .filter_map(Result::transpose).collect::<Result<Vec<_>, lopdf::Error>>()?;
        let revised = owner.iter().try_fold(structure.get_object_mut(id)?, |object, step| match step {
            Step::Key(key) => dictionary_mut(object)?.get_mut(key),
            Step::Index(index) => object.as_array_mut()?.get_mut(*index).ok_or(lopdf::Error::InvalidOffset(*index)),
        })?;
        place(dictionary_mut(revised)?, key, (!kept.is_empty()).then_some(Object::Array(kept)));
        Ok::<_, lopdf::Error>(())
    })
}

// --- [LINKING]

fn associate_files(
    previous: &lopdf::Document, structure: &mut lopdf::Document, owners: &BTreeMap<ObjectId, Option<&[u8]>>, files: &[Attachment<'_>],
) -> Result<(), lopdf::Error> {
    let reachable = structure.traverse_objects(|_| {});
    let mut mapped = HashMap::new();
    owners.iter().try_for_each(|(&owner, &relationship)| {
        let mut revised = files.iter().map(|file| {
            let specification = ptr::from_ref(file.specification);
            let replacement = relationship.map(|relationship| -> Result<Object, lopdf::Error> {
                let variant = match mapped.get(&(specification, relationship)).copied() {
                    Some(id) => id,
                    None => register_variant(structure, file, relationship)?,
                };
                mapped.insert((specification, relationship), variant);
                Ok(Object::Reference(variant))
            }).transpose()?;
            Ok::<_, lopdf::Error>((specification, replacement))
        }).collect::<Result<HashMap<_, _>, _>>()?;
        let mut seen = HashSet::new();
        let mut items = array(previous, dictionary(previous.get_object(owner)?)?, AF)?.iter().map(|item| {
            let specification = previous.dereference(item)?.1;
            let pointer = ptr::from_ref(specification);
            Ok::<_, lopdf::Error>(follow(item, pointer, &mut revised, &mut seen))
        }).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
        items.extend(files.iter().filter_map(|file| revised.remove(&ptr::from_ref(file.specification)).flatten()));
        set_array(structure, owner, AF, items)
    })?;
    remove_orphans(structure, reachable);
    Ok(())
}

fn follow(item: &Object, identity: *const Object, revised: &mut HashMap<*const Object, Option<Object>>, seen: &mut HashSet<*const Object>) -> Option<Object> {
    match (revised.remove(&identity), seen.contains(&identity)) {
        (None, false) => Some(item.clone()),
        (None, true) => None,
        (Some(replacement), _) => {
            seen.insert(identity);
            replacement
        }
    }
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
    let embedded = nested(structure, source, &[EF])?.into_iter().flat_map(Dictionary::iter).map(|(_, object)| structure.dereference(object))
        .filter_map(|stream| stream.map(|(id, object)| match object {
            Object::Stream(stream) if !stream.dict.has(SUBTYPE) => id,
            _ => None,
        }).transpose()).collect::<Result<BTreeSet<_>, _>>()?;
    embedded.into_iter().try_for_each(|id| {
        structure.get_object_mut(id)?.as_stream_mut()?.dict.set(SUBTYPE, Object::Name(BINARY_MEDIA_TYPE.to_vec()));
        Ok(())
    })
}

// --- [TRAVERSAL]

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

fn at<'document>(structure: &'document lopdf::Document, object: ObjectId, path: &[Step<'_>]) -> Result<&'document Dictionary, lopdf::Error> {
    path.iter().try_fold(structure.get_object(object)?, |object, step| match step {
        Step::Key(key) => dictionary(object)?.get(key),
        Step::Index(index) => object.as_array()?.get(*index).ok_or(lopdf::Error::InvalidOffset(*index)),
    }).and_then(dictionary)
}
