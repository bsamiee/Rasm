use core::{mem, ptr};
use std::collections::{BTreeMap, HashMap, HashSet};

use hayro_syntax::object::dict::keys::{COLLECTION, D, EMBEDDED_FILES, N, NAMES, NEXT, S, T};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, text_string};

use super::{catalog_entry_mut, child_target};
use crate::objects::trees::{self, Kind, Leaf, Slot};
use crate::objects::{entry, nested, place, resolved};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Index<'document>(HashMap<String, Vec<(&'document Object, Leaf<'document>)>>);

impl<'document> Index<'document> {
    pub(super) fn member(&self, name: &str, specification: Option<&Object>) -> Result<&Leaf<'document>, lopdf::Error> {
        self.0
            .get(name)
            .into_iter()
            .flatten()
            .filter_map(|(file, leaf)| specification.is_none_or(|source| ptr::eq(source, *file)).then_some(leaf))
            .exactly_one()
            .map_err(|matches| lopdf::Error::DictKey(format!("expected one collection entry for {name}, found {}", matches.count())))
    }
}

struct Navigation<'document> {
    source: &'document lopdf::Document,
    aliases: HashMap<&'document [u8], Option<Vec<u8>>>,
    path: HashSet<ObjectId>,
}

impl Navigation<'_> {
    fn update(&mut self, structure: &mut lopdf::Document, objects: &[ObjectId]) -> Result<(), lopdf::Error> {
        let initial = nested(self.source, self.source.catalog()?, &[COLLECTION])?.map(|collection| entry(self.source, collection, D)).transpose()?.flatten().map(Object::as_str).transpose()?;
        initial
            .and_then(|name| self.aliases.get(name))
            .map(|name| {
                place(catalog_entry_mut(structure, COLLECTION)?, D, name.clone().map(Object::string_literal));
                Ok::<_, lopdf::Error>(())
            })
            .transpose()?;
        let removed = objects
            .iter()
            .map(|id| {
                let keep = structure.objects.get_mut(id).map(|object| self.visit(object)).transpose()?;
                Ok::<_, lopdf::Error>((keep == Some(false)).then_some(*id))
            })
            .filter_map(Result::transpose)
            .collect::<Result<HashSet<_>, _>>()?;
        let linked = |value: &Object| !matches!(value, Object::Reference(id) if removed.contains(id));
        let prune = |fields: &mut Dictionary| fields.as_hashmap_mut().retain(|_, value| linked(value));
        (!removed.is_empty()).then(|| {
            structure.traverse_objects(|object| match object {
                Object::Array(items) => items.retain(linked),
                Object::Dictionary(fields) => prune(fields),
                Object::Stream(stream) => prune(&mut stream.dict),
                _ => (),
            })
        });
        Ok(())
    }

    // --- [EMBEDDED_TARGETS]

    #[stacksafe::stacksafe]
    fn visit(&mut self, object: &mut Object) -> Result<bool, lopdf::Error> {
        match object {
            Object::Array(items) => {
                *items = mem::take(items).into_iter().map(|mut value| Ok::<_, lopdf::Error>(self.visit(&mut value)?.then_some(value))).filter_map(Result::transpose).collect::<Result<_, _>>()?;
                Ok(true)
            }
            Object::Stream(stream) => self.fields(&mut stream.dict),
            Object::Dictionary(action) => {
                let local = action.has(T) && matches!(entry(self.source, action, S)?, Some(Object::Name(name)) if name == b"GoToE");
                let target = local.then(|| child_target(self.source, action)).transpose()?.flatten();
                match target.and_then(|(child, name)| Some((child, self.aliases.get(name)?))) {
                    Some((_, None)) => {
                        let next = action.remove(NEXT);
                        let successor = self.promote(next)?;
                        let keep = successor.is_some();
                        *object = successor.unwrap_or(Object::Null);
                        Ok(keep)
                    }
                    Some((child, Some(name))) => {
                        let mut revised = child.clone();
                        revised.set(N, Object::string_literal(name.clone()));
                        action.set(T, revised);
                        self.fields(action)
                    }
                    None => self.fields(action),
                }
            }
            _ => Ok(true),
        }
    }

    fn fields(&mut self, fields: &mut Dictionary) -> Result<bool, lopdf::Error> {
        let removed = fields.iter_mut().map(|(key, value)| Ok::<_, lopdf::Error>((!self.visit(value)?).then(|| key.clone()))).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
        removed.into_iter().for_each(|key| {
            fields.remove(&key);
        });
        Ok(true)
    }

    // --- [ACTION_SEQUENCES]

    fn promote(&mut self, next: Option<Object>) -> Result<Option<Object>, lopdf::Error> {
        let mut actions = Vec::new();
        next.into_iter().try_for_each(|value| self.successors(value, &mut actions))?;
        let mut actions = actions.into_iter();
        match actions.next() {
            Some(mut head) if !actions.as_slice().is_empty() => {
                let first = head.as_dict_mut()?;
                let mut sequence = match first.remove(NEXT) {
                    Some(Object::Array(items)) => items,
                    Some(Object::Reference(id)) if let Object::Array(items) = self.source.get_object(id)? => {
                        let mut children = Vec::new();
                        items.iter().try_for_each(|value| self.successors(value.clone(), &mut children))?;
                        children
                    }
                    Some(item) => vec![item],
                    None => Vec::new(),
                };
                sequence.extend(actions);
                first.set(NEXT, sequence);
                Ok(Some(head))
            }
            first => Ok(first),
        }
    }

    #[stacksafe::stacksafe]
    fn successors(&mut self, mut value: Object, actions: &mut Vec<Object>) -> Result<(), lopdf::Error> {
        match value {
            Object::Null => (),
            Object::Reference(id) => {
                self.path.insert(id).ok_or(lopdf::Error::ReferenceCycle(id))?;
                self.successors(self.source.get_object(id)?.clone(), actions)?;
                self.path.remove(&id);
            }
            Object::Array(items) => items.into_iter().try_for_each(|item| self.successors(item, actions))?,
            _ => actions.extend(self.visit(&mut value)?.then_some(value)),
        }
        Ok(())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DIRECTORY_LOOKUP]

pub(super) fn directory(structure: &lopdf::Document) -> Result<impl Iterator<Item = Result<Leaf<'_>, lopdf::Error>>, lopdf::Error> {
    let names = nested(structure, structure.catalog()?, &[NAMES])?;
    let root = names.and_then(|names| names.as_hashmap().get(EMBEDDED_FILES));
    Ok(trees::leaves(structure, root, Kind::Names))
}

pub(super) fn index(structure: &lopdf::Document) -> Result<Index<'_>, lopdf::Error> {
    directory(structure)?
        .map(|leaf| {
            let leaf = leaf?;
            Ok((decode_text_string(leaf.key)?, (resolved(structure, leaf.value)?, leaf)))
        })
        .process_results(|entries| Index(entries.into_group_map()))
}

// --- [NAME_ASSIGNMENT]

pub(super) fn register<'data>(structure: &mut lopdf::Document, added: impl IntoIterator<Item = (&'data str, Object)>) -> Result<(), lopdf::Error> {
    let (mut indexed, taken): (BTreeMap<_, _>, Vec<_>) = directory(structure)?
        .map(|leaf| {
            let Leaf { key, value, .. } = leaf?;
            Ok::<_, lopdf::Error>(((key.as_str()?.to_vec(), value.clone()), decode_text_string(key)?))
        })
        .process_results(|entries| entries.unzip())?;
    let offered = added.into_iter().map(|(name, object)| (name.to_owned(), object));
    trees::aliases(taken, offered, |name, ordinal| format!("{name} ({ordinal})")).try_for_each(|entry| {
        let (alias, object) = entry?;
        indexed.insert(mem::take(text_string(&alias).as_str_mut()?), object);
        Ok::<_, lopdf::Error>(())
    })?;
    write_directory(structure, indexed)
}

pub(super) fn change(source: &lopdf::Document, structure: &mut lopdf::Document, objects: &[ObjectId], changes: HashMap<&[u8], Option<&str>>) -> Result<(), lopdf::Error> {
    let mut occupied = HashSet::new();
    let aliases = changes
        .into_iter()
        .map(|(old, next)| {
            let assigned = next
                .map(|name| {
                    occupied.insert(name).ok_or_else(|| lopdf::Error::DictKey(format!("collection alias already used by {name}")))?;
                    Ok::<_, lopdf::Error>(mem::take(text_string(name).as_str_mut()?))
                })
                .transpose()?;
            Ok::<_, lopdf::Error>((old, assigned))
        })
        .collect::<Result<HashMap<_, _>, _>>()?;
    let mut navigation = Navigation { source, aliases, path: HashSet::new() };
    navigation.update(structure, objects)?;
    let files = directory(structure)?
        .map(|leaf| {
            let Leaf { key, value, .. } = leaf?;
            let raw = key.as_str()?;
            let assigned = match navigation.aliases.remove(raw) {
                Some(next) => next,
                None => {
                    let name = decode_text_string(key)?;
                    (!occupied.contains(name.as_str())).ok_or_else(|| lopdf::Error::DictKey(format!("collection alias already used by {name}")))?;
                    Some(raw.to_vec())
                }
            };
            Ok::<_, lopdf::Error>(assigned.map(|name| (name, value.clone())))
        })
        .filter_map(Result::transpose)
        .collect::<Result<_, _>>()?;
    write_directory(structure, files)
}

// --- [DIRECTORY_WRITING]

pub(super) fn member_mut(structure: &mut lopdf::Document, Slot { leaf, list, index }: Slot) -> Result<&mut Object, lopdf::Error> {
    let entries = match (leaf, list) {
        (_, Some(id)) => structure.get_object_mut(id)?,
        (Some(id), None) => structure.get_dictionary_mut(id)?.get_mut(NAMES)?,
        (None, None) => catalog_entry_mut(structure, NAMES)?.get_mut(EMBEDDED_FILES)?.as_dict_mut()?.get_mut(NAMES)?,
    };
    entries.as_array_mut()?.get_mut(index).ok_or(lopdf::Error::InvalidOffset(index))
}

fn write_directory(structure: &mut lopdf::Document, files: BTreeMap<Vec<u8>, Object>) -> Result<(), lopdf::Error> {
    let catalog = structure.catalog()?;
    let mut names = nested(structure, catalog, &[NAMES])?.cloned().unwrap_or_default();
    let tree = nested(structure, &names, &[EMBEDDED_FILES])?.cloned().unwrap_or_default();
    place(&mut names, EMBEDDED_FILES, trees::names(tree, files));
    place(structure.catalog_mut()?, NAMES, (!names.is_empty()).then_some(names.into()));
    Ok(())
}
