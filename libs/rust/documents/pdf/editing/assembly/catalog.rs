use core::iter;
use std::collections::{BTreeMap, HashSet};

use hayro_syntax::object::dict::keys::{A, AA, AF, ANNOTS, C, COUNT, D, DEST, DESTS, EMBEDDED_FILES, F, FIRST, N, NAMES, NEXT, OPEN_ACTION, OUTLINES, R, S, SE, SUBTYPE, T, TYPE};
use lopdf::{Dictionary, Object, ObjectId, dictionary};
use nonempty_collections::NEVec;

use super::placement::Placement;
use super::Assembly;
use crate::navigation::linked;
use crate::objects::trees::{self, Kind, Leaf, leaves, unique};
use crate::objects::{entry, explicit, nested, place, resolved};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Default)]
struct Directory {
    legacy: BTreeMap<Vec<u8>, Object>,
    names: BTreeMap<Vec<u8>, BTreeMap<Vec<u8>, Object>>,
    embedded_names: BTreeMap<Vec<u8>, Vec<u8>>,
}

struct Outlines<'assembly, 'source> {
    assembly: &'assembly mut Assembly,
    directory: &'source Directory,
    seen: &'assembly mut HashSet<ObjectId>,
}

impl Directory {
    fn read(structure: &lopdf::Document, catalog: &Dictionary) -> Result<Self, lopdf::Error> {
        let legacy = nested(structure, catalog, &[DESTS])?.into_iter().flat_map(Dictionary::iter).map(|(name, value)| (name.clone(), value.clone())).collect();
        let names = nested(structure, catalog, &[NAMES])?
            .into_iter()
            .flat_map(Dictionary::iter)
            .map(|(kind, node)| {
                let listed = leaves(structure, Some(node), Kind::Names)
                    .map(|leaf| {
                        let Leaf { key, value, .. } = leaf?;
                        Ok((key.as_str()?.to_vec(), value.clone()))
                    })
                    .collect::<Result<_, lopdf::Error>>()?;
                Ok::<_, lopdf::Error>((kind.clone(), listed))
            })
            .collect::<Result<_, _>>()?;
        Ok(Self { legacy, names, ..Self::default() })
    }

    fn merge_names(&mut self, assembly: &Assembly, names: &mut BTreeMap<Vec<u8>, BTreeMap<Vec<u8>, Object>>) -> Result<(), lopdf::Error> {
        self.names.iter().try_for_each(|(kind, entries)| {
            let output = names.entry(kind.clone()).or_default();
            entries.iter().try_for_each(|(key, value)| match kind.as_slice() {
                DESTS if local(assembly, value)?.is_none() => Ok(()),
                _ => {
                    let renamed = unique(key, |name| output.contains_key(name), |name, ordinal| suffixed(name, ordinal))?;
                    (kind.as_slice() == EMBEDDED_FILES && &renamed != key).then(|| self.embedded_names.insert(key.clone(), renamed.clone()));
                    output.insert(renamed, value.clone());
                    Ok::<_, lopdf::Error>(())
                }
            })
        })
    }

    fn target(&self, assembly: &Assembly, value: &Object) -> Result<Option<Object>, lopdf::Error> {
        let value = resolved(&assembly.structure, value)?;
        let named = self.names.get(DESTS);
        let target = match value {
            Object::Name(name) => self.legacy.get(name).or_else(|| named.and_then(|entries| entries.get(name))),
            Object::String(name, _) => named.and_then(|entries| entries.get(name)).or_else(|| self.legacy.get(name)),
            _ => Some(value),
        };
        target.map(|value| local(assembly, value).map(|array| array.map(|array| Object::Array(array.to_vec())))).transpose().map(Option::flatten)
    }

    fn retarget(&self, assembly: &Assembly, holder: &mut Dictionary) -> Result<bool, lopdf::Error> {
        match (holder.as_hashmap().get(DEST), holder.as_hashmap().get(A)) {
            (Some(value), _) => self.target(assembly, value).map(|destination| {
                let kept = destination.is_some();
                place(holder, DEST, destination);
                kept
            }),
            (None, Some(action)) => self.actions(assembly, action, &mut HashSet::new()).map(|actions| {
                let action = combined(actions);
                let kept = action.is_some();
                place(holder, A, action);
                kept
            }),
            (None, None) => Ok(true),
        }
    }

    fn additional(&self, assembly: &Assembly, holder: &Dictionary) -> Result<Option<Object>, lopdf::Error> {
        nested(&assembly.structure, holder, &[AA])?.map(|actions| {
            actions.iter().map(|(event, action)| {
                self.actions(assembly, action, &mut HashSet::new()).map(|actions| combined(actions).map(|action| (event.clone(), action)))
            }).filter_map(Result::transpose).collect::<Result<Dictionary, _>>()
        }).transpose().map(|actions| actions.filter(|actions| !actions.is_empty()).map(Object::Dictionary))
    }

    fn embedded_target(&self, structure: &lopdf::Document, action: &Dictionary) -> Result<Option<Dictionary>, lopdf::Error> {
        (!self.embedded_names.is_empty() && entry(structure, action, F)?.is_none()).then(|| {
            nested(structure, action, &[T])?.map(|target| match entry(structure, target, R)? {
                Some(Object::Name(relation)) if relation == C => {
                    let name = entry(structure, target, N)?.map(Object::as_str).transpose()?;
                    Ok(name.and_then(|name| self.embedded_names.get(name)).map(|assigned| {
                        let mut target = target.clone();
                        target.set(N, Object::string_literal(assigned.clone()));
                        target
                    }))
                }
                _ => Ok(None),
            }).transpose().map(Option::flatten)
        }).transpose().map(Option::flatten)
    }

    #[stacksafe::stacksafe]
    fn actions(&self, assembly: &Assembly, source: &Object, path: &mut HashSet<ObjectId>) -> Result<Vec<Dictionary>, lopdf::Error> {
        let structure = &assembly.structure;
        let (reference, value) = structure.dereference(source)?;
        reference.map(|id| path.insert(id).then_some(()).ok_or(lopdf::Error::ReferenceCycle(id))).transpose()?;
        let result = match value {
            Object::Array(actions) => actions.iter().map(|action| self.actions(assembly, action, path)).collect::<Result<Vec<_>, _>>().map(|actions| actions.into_iter().flatten().collect()),
            Object::Dictionary(action) => {
                let next = action.as_hashmap().get(NEXT).map(|next| self.actions(assembly, next, path)).transpose()?.unwrap_or_default();
                let kept = match entry(structure, action, S)? {
                    Some(Object::Name(b"GoTo")) => action.as_hashmap().get(D).map(|destination| self.target(assembly, destination)).transpose()?.flatten().map(|target| {
                        let mut action = action.clone();
                        action.set(D, target);
                        action
                    }),
                    Some(Object::Name(b"GoToE")) => {
                        let mut copied = action.clone();
                        self.embedded_target(structure, action)?.map(|target| copied.set(T, target));
                        Some(copied)
                    }
                    _ => Some(action.clone()),
                };
                Ok(match kept {
                    Some(mut action) => {
                        place(&mut action, NEXT, sequence(next.into_iter().map(Object::Dictionary).collect()));
                        vec![action]
                    }
                    None => next,
                })
            }
            _ => Ok(Vec::new()),
        };
        reference.into_iter().for_each(|id| { path.remove(&id); });
        result
    }
}

impl Outlines<'_, '_> {
    #[stacksafe::stacksafe]
    fn children(&mut self, holder: &Dictionary) -> Result<Vec<(ObjectId, i64)>, lopdf::Error> {
        let mut current = reference(holder, FIRST)?;
        iter::from_fn(|| {
            current.take().map(|id| {
                self.seen.insert(id).then_some(()).ok_or(lopdf::Error::ReferenceCycle(id))?;
                let mut item = self.assembly.structure.get_dictionary(id)?.clone();
                current = reference(&item, NEXT)?;
                let children = self.children(&item)?;
                let retained = self.directory.retarget(self.assembly, &mut item)? || !children.is_empty();
                retained.then(|| {
                    let closed = entry(&self.assembly.structure, &item, COUNT)?.map(Object::as_i64).transpose()?.is_some_and(|count| count < 0);
                    let (visible, [first, last, _]) = linked(&mut self.assembly.structure, &children, id)?;
                    let count = match closed { true => -visible, false => visible };
                    [first, last, (COUNT, (count != 0).then(|| count.into()))].into_iter().for_each(|(key, value)| place(&mut item, key, value));
                    self.assembly.structure.set_object(id, item);
                    Ok::<_, lopdf::Error>((id, count))
                }).transpose()
            })
        })
        .filter_map(Result::transpose)
        .collect()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn merge(assembly: &mut Assembly, catalogs: &mut NEVec<Dictionary>, placed: &[Placement]) -> Result<HashSet<ObjectId>, lopdf::Error> {
    let directories = catalogs.iter().map(|catalog| Directory::read(&assembly.structure, catalog)).collect::<Result<Vec<_>, _>>()?;
    let opening = catalogs.first().as_hashmap().get(OPEN_ACTION).zip(directories.first()).map(|(opening, directory)| match resolved(&assembly.structure, opening)? {
        Object::Dictionary(_) => directory.actions(assembly, opening, &mut HashSet::new()).map(combined),
        _ => directory.target(assembly, opening),
    }).transpose()?.flatten();
    let additional = directories.first().map(|directory| directory.additional(assembly, catalogs.first())).transpose()?.flatten();
    let mut outlines = Vec::new();
    let mut bookmarks = HashSet::new();
    let mut files = Vec::new();
    let mut legacy = BTreeMap::new();
    let mut names = BTreeMap::<_, BTreeMap<_, _>>::new();
    iter::zip(iter::zip(catalogs.iter(), placed), directories).try_for_each(|((catalog, placement), mut directory)| {
        directory.merge_names(assembly, &mut names)?;
        placement.pages.iter().try_for_each(|&page| {
            let sheet = assembly.structure.get_dictionary(page)?;
            let actions = sheet.has(AA).then(|| directory.additional(assembly, sheet)).transpose()?;
            actions.map(|actions| assembly.structure.get_dictionary_mut(page).map(|sheet| place(sheet, AA, actions))).transpose().map(|_| ())
        })?;
        placement.originals.iter().try_for_each(|&page| annotations(assembly, page, &directory))?;
        nested(&assembly.structure, catalog, &[OUTLINES])?.cloned().map(|root| {
            Outlines { assembly, directory: &directory, seen: &mut bookmarks }.children(&root).map(|children| outlines.extend(children))
        }).transpose()?;
        files.extend(entry(&assembly.structure, catalog, AF)?.map(Object::as_array).transpose()?.into_iter().flatten().cloned());
        directory.legacy.into_iter().try_for_each(|(key, value)| {
            local(assembly, &value)?.map(|_| ()).map(|()| {
                let renamed = unique(&key, |name| legacy.contains_key(name), |name, ordinal| suffixed(name, ordinal))?;
                legacy.insert(renamed, value);
                Ok::<_, lopdf::Error>(())
            }).transpose().map(|_| ())
        })
    })?;
    let outline = (!outlines.is_empty()).then(|| {
        let root = assembly.structure.try_new_object_id()?;
        let (_, ends) = linked(&mut assembly.structure, &outlines, root)?;
        let mut node = dictionary! { TYPE => Object::Name(OUTLINES.to_vec()) };
        ends.into_iter().for_each(|(key, value)| place(&mut node, key, value));
        assembly.structure.set_object(root, node);
        Ok::<_, lopdf::Error>(Object::Reference(root))
    }).transpose()?;

    let names = names.into_iter().filter_map(|(kind, entries)| trees::names(Dictionary::new(), entries).map(|tree| (kind, tree))).collect::<Dictionary>();
    [
        (NAMES, (!names.is_empty()).then(|| names.into())),
        (DESTS, (!legacy.is_empty()).then(|| Object::Dictionary(legacy.into_iter().collect()))),
        (AF, (!files.is_empty()).then_some(Object::Array(files))),
        (OUTLINES, outline),
        (OPEN_ACTION, opening),
        (AA, additional),
    ].into_iter().for_each(|(key, value)| place(catalogs.first_mut(), key, value));
    Ok(bookmarks)
}

pub(super) fn retain_structure(structure: &mut lopdf::Document, bookmarks: HashSet<ObjectId>, tagged: Option<&HashSet<ObjectId>>) -> Result<(), lopdf::Error> {
    bookmarks.into_iter().try_for_each(|id| {
        let node = structure.get_dictionary(id)?;
        let removed = node.as_hashmap().get(SE).map(|target| structure.dereference(target).map(|(resolved, _)| {
            !tagged.zip(resolved).is_some_and(|(tagged, id)| tagged.contains(&id))
        })).transpose()?;
        removed.filter(|removed| *removed).map(|_| structure.get_dictionary_mut(id).map(|node| drop(node.remove(SE)))).transpose().map(|_| ())
    })
}

fn annotations(assembly: &mut Assembly, page: ObjectId, directory: &Directory) -> Result<(), lopdf::Error> {
    let listed = entry(&assembly.structure, assembly.structure.get_dictionary(page)?, ANNOTS)?.map(Object::as_array).transpose()?.cloned();
    listed.map(|listed| {
        let retained = listed.into_iter().map(|value| {
            let (reference, value) = assembly.structure.dereference(&value)?;
            match value {
                Object::Dictionary(value) => {
                    let mut annotation = value.clone();
                    let attached = annotation.has(DEST) || annotation.has(A);
                    let passive = !attached && !annotation.has(AA);
                    let retained = directory.retarget(assembly, &mut annotation)?;
                    let effects = directory.additional(assembly, &annotation)?;
                    let interactive = effects.is_some() || (attached && retained);
                    place(&mut annotation, AA, effects);
                    let is_link = matches!(entry(&assembly.structure, &annotation, SUBTYPE)?, Some(Object::Name(b"Link")));
                    Ok(match (passive || interactive || !is_link, reference) {
                        (true, Some(id)) => {
                            assembly.structure.set_object(id, annotation);
                            Some(Object::Reference(id))
                        }
                        (true, None) => Some(Object::Dictionary(annotation)),
                        (false, _) => None,
                    })
                }
                _ => Ok(None),
            }
        }).filter_map(Result::transpose).collect::<Result<Vec<_>, lopdf::Error>>()?;
        assembly.structure.get_dictionary_mut(page).map(|sheet| sheet.set(ANNOTS, retained))
    }).transpose().map(|_| ())
}

fn suffixed(name: &[u8], ordinal: usize) -> Vec<u8> {
    let suffix = format!(" {ordinal}");
    let mut name = name.to_vec();
    match name.as_slice() {
        [0xfe, 0xff, ..] => name.extend(suffix.encode_utf16().flat_map(u16::to_be_bytes)),
        [0xff, 0xfe, ..] => name.extend(suffix.encode_utf16().flat_map(u16::to_le_bytes)),
        _ => name.extend(suffix.bytes()),
    }
    name
}

fn local<'value>(assembly: &'value Assembly, value: &'value Object) -> Result<Option<&'value [Object]>, lopdf::Error> {
    Ok(explicit(&assembly.structure, value)?.filter(|items| matches!(items, [Object::Reference(page), ..] if assembly.held.contains(page))))
}

fn reference(holder: &Dictionary, key: &[u8]) -> Result<Option<ObjectId>, lopdf::Error> { holder.as_hashmap().get(key).filter(|value| !value.is_null()).map(Object::as_reference).transpose() }

fn sequence(actions: Vec<Object>) -> Option<Object> {
    match actions.as_slice() {
        [] => None,
        [_] => actions.into_iter().next(),
        [_, ..] => Some(Object::Array(actions)),
    }
}

fn combined(actions: Vec<Dictionary>) -> Option<Object> {
    let mut actions = actions.into_iter();
    let mut first = actions.next()?;
    let next = match first.remove(NEXT) {
        Some(Object::Array(next)) => next,
        Some(action) => vec![action],
        None => Vec::new(),
    };
    place(&mut first, NEXT, sequence(next.into_iter().chain(actions.map(Object::Dictionary)).collect()));
    Some(Object::Dictionary(first))
}
