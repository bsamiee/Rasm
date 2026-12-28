use core::ptr;
use std::collections::{BTreeMap, HashMap, HashSet};

use hayro_syntax::object::dict::keys::{C, COLLECTION, D, F, N, NEXT, R, S, T};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, Stream, StringFormat, decode_text_string, text_string};

use super::{directory, reachable, write_directory};
use crate::objects::trees::Leaf;
use crate::objects::{entry, nested, place, resolved};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Index<'document>(HashMap<String, Vec<(&'document Object, Leaf<'document>)>>);

impl<'document> Index<'document> {
    pub(super) fn member(&self, name: &str, specification: Option<&Object>) -> Result<&Leaf<'document>, lopdf::Error> {
        self.0.get(name).into_iter().flatten()
            .filter_map(|(file, leaf)| specification.is_none_or(|source| ptr::eq(source, *file)).then_some(leaf))
            .exactly_one().map_err(|_| lopdf::Error::DictKey(format!("unique collection entry {name}")))
    }
}

enum Edit {
    Replace(Object),
    Remove,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn index(structure: &lopdf::Document) -> Result<Index<'_>, lopdf::Error> {
    directory(structure)?.map(|leaf| {
        let leaf = leaf?;
        Ok((decode_text_string(leaf.key)?, (resolved(structure, leaf.value)?, leaf)))
    }).process_results(|entries| Index(entries.into_group_map()))
}

pub(super) fn change(structure: &mut lopdf::Document, changes: BTreeMap<Vec<u8>, Option<String>>) -> Result<(), lopdf::Error> {
    match changes.is_empty() {
        true => Ok(()),
        false => {
            let names = directory(structure)?.map(|leaf| {
                let Leaf { key, value, .. } = leaf?;
                Ok::<_, lopdf::Error>((key.as_str()?.to_vec(), value.clone()))
            }).collect::<Result<BTreeMap<_, _>, _>>()?;
            let aliases = renamed(&names, &changes)?;
            let remapped = names.into_iter().filter_map(|(raw, file)| match aliases.get(&raw) {
                Some(next) => next.clone().map(|name| (name, file)),
                None => Some((raw, file)),
            }).collect();
            actions(structure, &aliases)?;
            initial(structure, &aliases)?;
            write_directory(structure, remapped)
        }
    }
}

fn renamed(names: &BTreeMap<Vec<u8>, Object>, changes: &BTreeMap<Vec<u8>, Option<String>>) -> Result<BTreeMap<Vec<u8>, Option<Vec<u8>>>, lopdf::Error> {
    let mut occupied = names.keys().filter(|raw| !changes.contains_key(*raw)).map(|raw| decode_text_string(&Object::String(raw.clone(), StringFormat::Hexadecimal))).collect::<Result<HashSet<_>, _>>()?;
    changes.iter().map(|(old, next)| {
        let next = next.as_ref().map(|name| {
            occupied.insert(name.clone()).then_some(()).ok_or_else(|| lopdf::Error::DictKey(format!("collection alias already used by {name}")))?;
            text_string(name).as_str().map(<[u8]>::to_vec)
        }).transpose()?;
        Ok((old.clone(), next))
    }).collect()
}

fn initial(structure: &mut lopdf::Document, changes: &BTreeMap<Vec<u8>, Option<Vec<u8>>>) -> Result<(), lopdf::Error> {
    let collection = nested(structure, structure.catalog()?, &[COLLECTION])?;
    let initial = collection.map(|collection| entry(structure, collection, D)).transpose()?.flatten().map(Object::as_str).transpose()?;
    let revision = initial.and_then(|initial| changes.get(initial)).zip(collection).map(|(name, collection)| {
        let mut revised = collection.clone();
        place(&mut revised, D, name.clone().map(Object::string_literal));
        revised
    });
    revision.map(|collection| {
        structure.catalog_mut()?.set(COLLECTION, collection);
        Ok::<_, lopdf::Error>(())
    }).transpose().map(|_| ())
}

// --- [ACTIONS]

fn actions(structure: &mut lopdf::Document, aliases: &BTreeMap<Vec<u8>, Option<Vec<u8>>>) -> Result<(), lopdf::Error> {
    let edit = |object: &Object| local(structure, object, aliases, &HashSet::new());
    let revised = reachable(structure)?.map(|(id, object)| altered(object, &edit).map(|edit| edit.map(|edit| (id, edit))))
        .filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
    let mut withdrawn = HashSet::new();
    revised.into_iter().for_each(|(id, edit)| match edit {
        Edit::Replace(object) => structure.set_object(id, object),
        Edit::Remove => { withdrawn.insert(id); }
    });
    (!withdrawn.is_empty()).then(|| {
        let patches = reachable(structure)?.filter(|(id, _)| !withdrawn.contains(id)).filter_map(|(id, object)| {
            let edit_reference = |object: &Object| Ok(object.as_reference().is_ok_and(|id| withdrawn.contains(&id)).then_some(Edit::Remove));
            altered(object, &edit_reference).transpose().map(|edited| edited.map(|edited| (id, edited)))
        }).collect::<Result<Vec<_>, _>>()?;
        patches.into_iter().for_each(|(id, edit)| match edit {
            Edit::Replace(object) => structure.set_object(id, object),
            Edit::Remove => structure.set_object(id, Object::Null),
        });
        Ok::<_, lopdf::Error>(())
    }).transpose().map(|_| ())
}

fn local(structure: &lopdf::Document, object: &Object, aliases: &BTreeMap<Vec<u8>, Option<Vec<u8>>>, path: &HashSet<ObjectId>) -> Result<Option<Edit>, lopdf::Error> {
    let action = object.as_dict().ok();
    let target = action.map(|action| match action.as_hashmap().get(S) {
        Some(kind) if resolved(structure, kind)?.as_name().ok() == Some(b"GoToE") && entry(structure, action, F)?.is_none() => nested(structure, action, &[T]),
        _ => Ok(None),
    }).transpose()?.flatten();
    let revision = target.map(|target| match entry(structure, target, R)? {
        Some(Object::Name(kind)) if kind == C => entry(structure, target, N)?.map(Object::as_str).transpose().map(|name| name.and_then(|name| aliases.get(name))),
        _ => Ok(None),
    }).transpose()?.flatten();
    match action.zip(target).zip(revision) {
        None => Ok(None),
        Some(((action, target), Some(name))) => {
            let mut target = target.clone();
            target.set(N, Object::string_literal(name.clone()));
            let following = following(structure, action, aliases, path)?;
            let mut revised = action.clone();
            revised.set(T, target);
            place(&mut revised, NEXT, following);
            Ok(Some(Edit::Replace(revised.into())))
        }
        Some(((action, _), None)) => next(structure, following(structure, action, aliases, path)?, aliases, path).map(Some),
    }
}

fn following(structure: &lopdf::Document, action: &Dictionary, aliases: &BTreeMap<Vec<u8>, Option<Vec<u8>>>, path: &HashSet<ObjectId>) -> Result<Option<Object>, lopdf::Error> {
    action.as_hashmap().get(NEXT).map(|next| {
        Ok::<_, lopdf::Error>(match altered(next, &|object| local(structure, object, aliases, path))? {
            Some(Edit::Replace(edited)) => Some(edited),
            Some(Edit::Remove) => None,
            None => Some(next.clone()),
        })
    }).transpose().map(Option::flatten)
}

#[stacksafe::stacksafe]
fn next(
    structure: &lopdf::Document, following: Option<Object>, aliases: &BTreeMap<Vec<u8>, Option<Vec<u8>>>, path: &HashSet<ObjectId>,
) -> Result<Edit, lopdf::Error> {
    let outcome = following.as_ref().map(|next| structure.dereference(next)).transpose()?;
    match outcome {
        None | Some((_, Object::Null)) => Ok(Edit::Remove),
        Some((identity, Object::Array(actions))) => {
            let path = visit(path, identity)?;
            let actions = actions.iter().map(|action| repair(structure, action, aliases, &path, identity.is_some()))
                .filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
            promoted(structure, actions)
        }
        Some((Some(identity), action)) => match local(structure, action, aliases, &visit(path, Some(identity))?)? {
            Some(edited) => Ok(edited),
            None => Ok(following.map_or(Edit::Remove, Edit::Replace)),
        },
        Some((None, _)) => Ok(following.map_or(Edit::Remove, Edit::Replace)),
    }
}

fn repair(
    structure: &lopdf::Document, action: &Object, aliases: &BTreeMap<Vec<u8>, Option<Vec<u8>>>, path: &HashSet<ObjectId>, direct: bool,
) -> Result<Option<Object>, lopdf::Error> {
    let (id, resolved) = structure.dereference(action)?;
    let edited = (id.is_some() || direct).then(|| local(structure, resolved, aliases, &visit(path, id)?)).transpose()?.flatten();
    Ok(match edited {
        Some(Edit::Remove) => None,
        Some(Edit::Replace(edited)) => Some(edited),
        None => Some(action.clone()),
    })
}

fn visit(path: &HashSet<ObjectId>, id: Option<ObjectId>) -> Result<HashSet<ObjectId>, lopdf::Error> {
    let mut path = path.clone();
    id.map(|id| path.insert(id).then_some(()).ok_or(lopdf::Error::ReferenceCycle(id))).transpose()?;
    Ok(path)
}

fn promoted(structure: &lopdf::Document, actions: Vec<Object>) -> Result<Edit, lopdf::Error> {
    match actions.as_slice() {
            [] => Ok(Edit::Remove),
            [first, others @ ..] => {
                let mut first = resolved(structure, first)?.as_dict()?.clone();
                let prior = entry(structure, &first, NEXT)?;
                let before = match prior {
                    Some(Object::Array(values)) => values.clone(),
                    Some(value) => vec![value.clone()],
                    None => Vec::new(),
                };
                (!others.is_empty()).then(|| first.set(NEXT, before.into_iter().chain(others.iter().cloned()).collect::<Vec<_>>()));
                Ok(Edit::Replace(first.into()))
            }
    }
}

#[stacksafe::stacksafe]
fn altered<F>(object: &Object, edit: &F) -> Result<Option<Edit>, lopdf::Error>
where F: Fn(&Object) -> Result<Option<Edit>, lopdf::Error> {
    let revised = |values: &[Object]| {
        let changes = values.iter().map(|value| altered(value, edit)).collect::<Result<Vec<_>, _>>()?;
        Ok::<_, lopdf::Error>(changes.iter().any(Option::is_some).then(|| values.iter().zip(changes).filter_map(|(value, change)| {
            match change {
                None => Some(value.clone()),
                Some(Edit::Replace(revised)) => Some(revised),
                Some(Edit::Remove) => None,
            }
        }).collect::<Vec<_>>()))
    };
    let fields = |dictionary: &Dictionary| {
        let changes = dictionary.iter().map(|(key, value)| altered(value, edit).map(|edit| edit.map(|edit| (key, edit))))
            .filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
        Ok::<_, lopdf::Error>((!changes.is_empty()).then(|| {
            let mut dictionary = dictionary.clone();
            changes.into_iter().for_each(|(key, edit)| match edit {
                Edit::Replace(revised) => dictionary.set(key.clone(), revised),
                Edit::Remove => { dictionary.remove(key); }
            });
            dictionary
        }))
    };
    match edit(object)? {
        Some(edit) => Ok(Some(edit)),
        None => match object {
            Object::Array(values) => revised(values).map(|values| values.map(|values| Edit::Replace(Object::Array(values)))),
            Object::Dictionary(dictionary) => fields(dictionary).map(|dictionary| dictionary.map(|dictionary| Edit::Replace(dictionary.into()))),
            Object::Stream(stream) => fields(&stream.dict).map(|dictionary| dictionary.map(|dict| Edit::Replace(Stream { dict, ..stream.clone() }.into()))),
            _ => Ok(None),
        }
    }
}
