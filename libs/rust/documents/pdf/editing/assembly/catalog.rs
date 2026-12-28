use core::{iter, mem};
use std::borrow::Cow;
use std::collections::hash_map::Entry;
use std::collections::{BTreeMap, HashMap, HashSet};

use hayro_syntax::object::dict::keys::{A, AA, AF, ANNOTS, COLLECTION, COUNT, D, DEST, DESTS, EMBEDDED_FILES, EXTENSIONS, FIRST, N, NAMES, NEXT, OPEN_ACTION, OUTLINES, S, SE, SUBTYPE, T, TYPE};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, dictionary, text_string};
use nonempty_collections::{NEVec, NonEmptyIterator};

use super::placement::Placement;
use super::Assembly;
use crate::attachments::{child_target, portfolio};
use crate::navigation::linked;
use crate::objects::trees::{self, Kind, Leaf, leaves};
use crate::objects::{entry, explicit, nested, place, resolved};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Default)]
struct Directory {
    legacy: HashMap<Vec<u8>, Option<Object>>,
    named: HashMap<Vec<u8>, Option<Object>>,
    embedded_names: BTreeMap<Vec<u8>, Vec<u8>>,
    actions: HashMap<ObjectId, Option<Object>>,
}

struct Outlines<'assembly> {
    assembly: &'assembly mut Assembly,
    directory: &'assembly mut Directory,
    seen: &'assembly mut HashSet<ObjectId>,
}

impl Directory {
    fn merge(assembly: &Assembly, catalogs: &NEVec<Dictionary>) -> Result<(NEVec<Self>, Dictionary, Dictionary), lopdf::Error> {
        let structure = &assembly.structure;
        let mut groups = BTreeMap::<_, Vec<_>>::new();
        let mut destinations = Vec::new();
        let mut files = Vec::new();
        let mut directories = catalogs.nonempty_iter().enumerate().map(|(index, catalog)| {
            let mut directory = Self::default();
            let legacy = nested(structure, catalog, &[DESTS])?;
            legacy.into_iter().flat_map(Dictionary::iter).try_for_each(|(key, value)| {
                let target = local(assembly, value)?;
                target.is_some().then(|| destinations.push((Cow::Borrowed(key.as_slice()), value)));
                directory.legacy.insert(key.clone(), target);
                Ok::<_, lopdf::Error>(())
            })?;
            let names = nested(structure, catalog, &[NAMES])?;
            let trees = names.into_iter().flat_map(Dictionary::iter);
            let mut entries = trees.flat_map(|(kind, node)| leaves(structure, Some(node), Kind::Names).map(move |leaf| (kind, leaf)));
            entries.try_for_each(|(kind, leaf)| {
                let Leaf { key, value, .. } = leaf?;
                let raw = key.as_str()?;
                match kind.as_slice() {
                    EMBEDDED_FILES => files.push((decode_text_string(key)?, index, raw, value)),
                    DESTS => {
                        let target = local(assembly, value)?;
                        groups.entry(kind).or_default().extend(target.is_some().then_some((Cow::Borrowed(raw), value)));
                        directory.named.insert(raw.to_vec(), target);
                    }
                    _ => groups.entry(kind).or_default().push((Cow::Borrowed(raw), value)),
                }
                Ok::<_, lopdf::Error>(())
            })?;
            Ok::<_, lopdf::Error>(directory)
        }).collect::<Result<NEVec<_>, _>>()?;
        let mut names = groups.into_iter().map(|(kind, entries)| {
            let assigned = aliases(entries).collect::<Result<_, _>>()?;
            Ok::<_, lopdf::Error>(trees::names(Dictionary::new(), assigned).map(|tree| (kind.clone(), tree)))
        }).filter_map(Result::transpose).collect::<Result<Dictionary, _>>()?;
        let offered = files.iter().map(|(name, index, raw, value)| (Cow::Borrowed(name.as_str()), (*index, *raw, *value)));
        let assigned = trees::aliases([], offered, |name, ordinal| Cow::Owned(format!("{name} {ordinal}"))).map(|entry| {
            let (alias, (index, raw, file)) = entry?;
            let key = match alias {
                Cow::Borrowed(_) => raw.to_vec(),
                Cow::Owned(text) => {
                    let key = mem::take(text_string(&text).as_str_mut()?);
                    directories[index].embedded_names.insert(raw.to_vec(), key.clone());
                    key
                }
            };
            Ok::<_, lopdf::Error>((key, file.clone()))
        }).collect::<Result<_, _>>()?;
        place(&mut names, EMBEDDED_FILES, trees::names(Dictionary::new(), assigned));
        Ok((directories, names, aliases(destinations).collect::<Result<_, _>>()?))
    }

    fn target(&self, assembly: &Assembly, value: &Object) -> Result<Option<Object>, lopdf::Error> {
        match resolved(&assembly.structure, value)? {
            Object::Name(name) => Ok(self.legacy.get(name).or_else(|| self.named.get(name)).cloned().flatten()),
            Object::String(name, _) => Ok(self.named.get(name).or_else(|| self.legacy.get(name)).cloned().flatten()),
            explicit => local(assembly, explicit),
        }
    }

    fn retarget(&mut self, assembly: &Assembly, holder: &mut Dictionary) -> Result<bool, lopdf::Error> {
        let replacement = match (holder.as_hashmap().get(DEST), holder.as_hashmap().get(A)) {
            (Some(value), _) => Some((DEST, self.target(assembly, value)?)),
            (None, Some(action)) => Some((A, self.action(assembly, action)?)),
            (None, None) => None,
        };
        Ok(replacement.is_none_or(|(key, value)| {
            let active = value.is_some();
            place(holder, key, value);
            active
        }))
    }

    fn additional(&mut self, assembly: &Assembly, holder: &Dictionary) -> Result<Option<Object>, lopdf::Error> {
        let events = nested(&assembly.structure, holder, &[AA])?;
        let actions = events.into_iter().flat_map(Dictionary::iter).map(|(event, source)| {
            let assigned = self.action(assembly, source)?;
            Ok::<_, lopdf::Error>(assigned.map(|action| (event.clone(), action)))
        }).filter_map(Result::transpose).collect::<Result<Dictionary, _>>()?;
        Ok((!actions.is_empty()).then_some(Object::Dictionary(actions)))
    }

    fn embedded_target(&self, structure: &lopdf::Document, action: &Dictionary) -> Result<Option<Dictionary>, lopdf::Error> {
        let target = (!self.embedded_names.is_empty()).then(|| child_target(structure, action)).transpose()?.flatten();
        Ok(target.and_then(|(fields, name)| {
            let assigned = self.embedded_names.get(name)?;
            let mut target = fields.clone();
            target.set(N, Object::string_literal(assigned.clone()));
            Some(target)
        }))
    }

    fn action(&mut self, assembly: &Assembly, source: &Object) -> Result<Option<Object>, lopdf::Error> {
        let mut actions = self.sequence(assembly, source)?.into_iter();
        match actions.next() {
            Some(first) if !actions.as_slice().is_empty() => {
                let mut head = match first {
                    Object::Reference(id) => self.actions[&id].as_ref().ok_or(lopdf::Error::ReferenceCycle(id))?.as_dict()?.clone(),
                    mut direct => mem::take(direct.as_dict_mut()?),
                };
                let mut next = match head.remove(NEXT) {
                    Some(Object::Array(next)) => next,
                    Some(action) => vec![action],
                    None => Vec::new(),
                };
                next.extend(actions);
                place(&mut head, NEXT, sequence(next));
                Ok(Some(Object::Dictionary(head)))
            }
            first => Ok(first),
        }
    }

    #[stacksafe::stacksafe]
    fn sequence(&mut self, assembly: &Assembly, source: &Object) -> Result<Vec<Object>, lopdf::Error> {
        let (reference, value) = assembly.structure.dereference(source)?;
        match reference {
            Some(id) => {
                let translated = match self.actions.entry(id) {
                    Entry::Occupied(entry) => entry.into_mut().as_ref().ok_or(lopdf::Error::ReferenceCycle(id))?,
                    Entry::Vacant(entry) => {
                        entry.insert(None);
                        let translated = self.translate(assembly, value)?;
                        self.actions.entry(id).or_default().insert(translated)
                    }
                };
                match translated {
                    Object::Array(items) => Ok(items.clone()),
                    _ => Ok(vec![Object::Reference(id)]),
                }
            }
            None => Ok(match self.translate(assembly, value)? {
                Object::Array(items) => items,
                item => vec![item],
            }),
        }
    }

    fn translate(&mut self, assembly: &Assembly, value: &Object) -> Result<Object, lopdf::Error> {
        let structure = &assembly.structure;
        match value {
            Object::Array(actions) => actions.iter().map(|item| self.sequence(assembly, item)).flatten_ok().collect::<Result<_, _>>().map(Object::Array),
            Object::Dictionary(action) => {
                let next = action.as_hashmap().get(NEXT).map(|item| self.sequence(assembly, item)).transpose()?.unwrap_or_default();
                let fields = || action.iter().filter(|(key, _)| key.as_slice() != NEXT).map(|(key, item)| (key.clone(), item.clone())).collect::<Dictionary>();
                let updated = match entry(structure, action, S)? {
                    Some(Object::Name(b"GoTo")) => {
                        let target = action.as_hashmap().get(D).map(|destination| self.target(assembly, destination)).transpose()?.flatten();
                        target.map(|target| {
                            let mut retained = fields();
                            retained.set(D, target);
                            retained
                        })
                    }
                    Some(Object::Name(b"GoToE")) => {
                        let mut retained = fields();
                        self.embedded_target(structure, action)?.into_iter().for_each(|target| retained.set(T, target));
                        Some(retained)
                    }
                    _ => Some(fields()),
                };
                Ok(match updated {
                    Some(mut kept) => {
                        place(&mut kept, NEXT, sequence(next));
                        Object::Dictionary(kept)
                    }
                    None => Object::Array(next),
                })
            }
            _ => Ok(Object::Array(Vec::new())),
        }
    }
}

impl Outlines<'_> {
    #[stacksafe::stacksafe]
    fn children(&mut self, holder: &Dictionary) -> Result<Vec<(ObjectId, i64)>, lopdf::Error> {
        let mut pending = Vec::from_iter(reference(holder, FIRST)?);
        iter::from_fn(|| {
            pending.pop().map(|id| {
                self.seen.insert(id).then_some(()).ok_or(lopdf::Error::ReferenceCycle(id))?;
                let mut item = mem::take(self.assembly.structure.get_dictionary_mut(id)?);
                pending.extend(reference(&item, NEXT)?);
                let children = self.children(&item)?;
                let retained = self.directory.retarget(self.assembly, &mut item)? || !children.is_empty();
                retained.then(|| self.attach(id, item, &children)).transpose()
            })
        }).filter_map(Result::transpose).collect()
    }

    fn attach(&mut self, id: ObjectId, mut item: Dictionary, children: &[(ObjectId, i64)]) -> Result<(ObjectId, i64), lopdf::Error> {
        let (visible, [first, last, _]) = linked(&mut self.assembly.structure, children, id)?;
        let count = match entry(&self.assembly.structure, &item, COUNT)? {
            Some(prior) if prior.as_i64()? < 0 => -visible,
            _ => visible,
        };
        [first, last, (COUNT, (count != 0).then(|| count.into()))].into_iter().for_each(|(key, value)| place(&mut item, key, value));
        self.assembly.structure.set_object(id, item);
        Ok((id, count))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn merge(assembly: &mut Assembly, catalogs: &mut NEVec<Dictionary>, placed: &[Placement]) -> Result<HashSet<ObjectId>, lopdf::Error> {
    let (mut directories, mut names, legacy) = Directory::merge(assembly, catalogs)?;
    let sources = iter::zip(&*catalogs, &directories).map(|(catalog, directory)| (catalog, &directory.embedded_names));
    let collection = portfolio::merge(&mut assembly.structure, &mut names, sources)?;
    let extensions = crate::objects::extensions(catalogs.iter().map(|catalog| (&assembly.structure, catalog)))?;
    let first = directories.first_mut();
    let opening = catalogs.first().as_hashmap().get(OPEN_ACTION).map(|opening| match resolved(&assembly.structure, opening)? {
        Object::Dictionary(_) => first.action(assembly, opening),
        _ => first.target(assembly, opening),
    }).transpose()?.flatten();
    let additional = first.additional(assembly, catalogs.first())?;
    let mut outlines = Vec::new();
    let mut bookmarks = HashSet::new();
    let mut files = Vec::new();
    iter::zip(iter::zip(&*catalogs, placed), directories).try_for_each(|((catalog, placement), mut directory)| {
        placement.pages.iter().try_for_each(|&page| {
            let sheet = assembly.structure.get_dictionary(page)?;
            let actions = sheet.has(AA).then(|| directory.additional(assembly, sheet)).transpose()?;
            actions.into_iter().try_for_each(|actions| {
                place(assembly.structure.get_dictionary_mut(page)?, AA, actions);
                Ok::<_, lopdf::Error>(())
            })
        })?;
        placement.originals.iter().try_for_each(|&page| annotations(assembly, page, &mut directory))?;
        nested(&assembly.structure, catalog, &[OUTLINES])?.cloned().map(|root| {
            Outlines { assembly, directory: &mut directory, seen: &mut bookmarks }.children(&root).map(|children| outlines.extend(children))
        }).transpose()?;
        assembly.structure.objects.extend(directory.actions.into_iter().filter_map(|(id, action)| match action? {
            value @ Object::Dictionary(_) => Some((id, value)),
            _ => None,
        }));
        files.extend(entry(&assembly.structure, catalog, AF)?.map(Object::as_array).transpose()?.into_iter().flatten().cloned());
        Ok::<_, lopdf::Error>(())
    })?;
    let outline = (!outlines.is_empty()).then(|| {
        let root = assembly.structure.try_new_object_id()?;
        let (_, ends) = linked(&mut assembly.structure, &outlines, root)?;
        let mut node = dictionary! { TYPE => Object::Name(OUTLINES.to_vec()) };
        ends.into_iter().for_each(|(key, value)| place(&mut node, key, value));
        assembly.structure.set_object(root, node);
        Ok::<_, lopdf::Error>(Object::Reference(root))
    }).transpose()?;

    [
        (NAMES, (!names.is_empty()).then(|| names.into())),
        (COLLECTION, collection),
        (EXTENSIONS, extensions),
        (DESTS, (!legacy.is_empty()).then_some(Object::Dictionary(legacy))),
        (AF, (!files.is_empty()).then_some(Object::Array(files))),
        (OUTLINES, outline),
        (OPEN_ACTION, opening),
        (AA, additional),
    ].into_iter().for_each(|(key, value)| place(catalogs.first_mut(), key, value));
    Ok(bookmarks)
}

pub(super) fn retain_structure(structure: &mut lopdf::Document, bookmarks: HashSet<ObjectId>, tagged: Option<&HashSet<ObjectId>>) -> Result<(), lopdf::Error> {
    bookmarks.into_iter().try_for_each(|id| {
        let item = structure.get_dictionary(id)?;
        let target = item.as_hashmap().get(SE).map(|value| structure.dereference(value)).transpose()?;
        let keep = target.is_none_or(|(element, _)| element.zip(tagged).is_some_and(|(element, kept)| kept.contains(&element)));
        (!keep).then(|| structure.get_dictionary_mut(id).map(|node| node.remove(SE))).transpose()?;
        Ok(())
    })
}

fn annotations(assembly: &mut Assembly, page: ObjectId, directory: &mut Directory) -> Result<(), lopdf::Error> {
    let page_node = assembly.structure.get_dictionary(page)?;
    let listed = entry(&assembly.structure, page_node, ANNOTS)?.map(Object::as_array).transpose()?.cloned();
    let translate = |value| {
            let (reference, target) = assembly.structure.dereference(&value)?;
            match target {
                Object::Dictionary(fields) if fields.has(DEST) || fields.has(A) || fields.has(AA) => {
                    let mut annotation = fields.clone();
                    let active = (fields.has(DEST) || fields.has(A)) && directory.retarget(assembly, &mut annotation)?;
                    let effects = directory.additional(assembly, &annotation)?;
                    let link = matches!(entry(&assembly.structure, fields, SUBTYPE)?, Some(Object::Name(b"Link")));
                    let keep = active || effects.is_some() || !link;
                    place(&mut annotation, AA, effects);
                    Ok(match reference {
                        _ if !keep => None,
                        Some(id) => {
                            assembly.structure.set_object(id, annotation);
                            Some(value)
                        }
                        None => Some(Object::Dictionary(annotation)),
                    })
                }
                Object::Dictionary(_) => Ok(Some(value)),
                _ => Ok(None),
            }
        };
    let retained = listed.map(|items| items.into_iter().map(translate).filter_map(Result::transpose).collect::<Result<Vec<_>, lopdf::Error>>()).transpose()?;
    retained.into_iter().try_for_each(|items| assembly.structure.get_dictionary_mut(page).map(|sheet| sheet.set(ANNOTS, items)))
}

fn aliases<'key>(entries: Vec<(Cow<'key, [u8]>, &'key Object)>) -> impl Iterator<Item = Result<(Vec<u8>, Object), lopdf::Error>> {
    trees::aliases([], entries, |name, ordinal| {
        let suffix = format!(" {ordinal}");
        let mut bytes = name.to_vec();
        match name.as_ref() {
            [0xfe, 0xff, ..] => bytes.extend(suffix.encode_utf16().flat_map(u16::to_be_bytes)),
            [0xff, 0xfe, ..] => bytes.extend(suffix.encode_utf16().flat_map(u16::to_le_bytes)),
            _ => bytes.extend(suffix.bytes()),
        }
        Cow::Owned(bytes)
    }).map(|result| result.map(|(key, value)| (key.into_owned(), value.clone())))
}

fn local(assembly: &Assembly, value: &Object) -> Result<Option<Object>, lopdf::Error> {
    Ok(explicit(&assembly.structure, value)?
        .filter(|items| matches!(items, [Object::Reference(page), ..] if assembly.held.contains(page)))
        .map(|items| Object::Array(items.to_vec())))
}

fn reference(holder: &Dictionary, key: &[u8]) -> Result<Option<ObjectId>, lopdf::Error> { holder.as_hashmap().get(key).filter(|value| !value.is_null()).map(Object::as_reference).transpose() }

fn sequence(actions: Vec<Object>) -> Option<Object> {
    match &actions {
        [] => None,
        [_] => actions.into_iter().next(),
        [_, ..] => Some(Object::Array(actions)),
    }
}
