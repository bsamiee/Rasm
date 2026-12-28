use core::{iter, mem};
use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use hayro_syntax::object::dict::keys::{
    A, AF, ANNOT, C, CLASS_MAP, ID, ID_TREE, K, LANG, O, OBJ, P, PARENT_TREE, PARENT_TREE_NEXT_KEY, PART, PG, RECT, REF, ROLE_MAP, S, STRUCT_ELEM, STRUCT_PARENT, STRUCT_PARENTS, STRUCT_TREE_ROOT,
    SUBTYPE, TYPE,
};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, dictionary};

use super::placement::Placement;
use super::{Assembly, annotations};
use crate::accessibility::{Child, child, child_objects};
use crate::objects::trees::{self, Kind, Leaf, aliases, leaves};
use crate::objects::{dictionary_mut, entry, nested, place, references, resolved};

// --- [VALUES] --------------------------------------------------------------------------

const NAMESPACES: &[u8] = b"Namespaces";
const NS: &[u8] = b"NS";
const PDF20: &str = "http://iso.org/pdf2/ssn";
const PRONUNCIATION: &[u8] = b"PronunciationLexicon";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Default)]
struct Tree {
    children: Vec<ObjectId>,
    numbers: Vec<(i64, Object)>,
    roles: Dictionary,
    classes: Dictionary,
    identifiers: BTreeMap<Vec<u8>, Object>,
    namespaces: Vec<ObjectId>,
    files: Vec<Object>,
    pronunciation: Vec<Object>,
    elements: HashSet<ObjectId>,
}

impl Tree {
    fn append(&mut self, assembly: &mut Assembly, tree: &Dictionary, placement: &Placement, language: Option<&Object>) -> Result<(), lopdf::Error> {
        let structure = &mut assembly.structure;
        let annotated = placement.originals.iter().map(|&page| annotations(structure, page)).flatten_ok().collect::<Result<_, _>>()?;
        let associations = placement.originals.iter().map(|&id| (id, STRUCT_PARENTS)).collect();
        let mut hierarchy = Hierarchy { structure, sheets: &assembly.held, annotations: annotated, associations, path: HashSet::new(), kept: BTreeSet::new() };
        let top = references(child_objects(hierarchy.structure, tree)?).collect::<Vec<_>>();
        self.children.reserve(top.len());
        let previous = self.children.len();
        top.into_iter().try_for_each(|id| {
            let retained = hierarchy.prune(id, None)?;
            self.children.extend(retained.then_some(id));
            language.filter(|_| retained).into_iter().try_for_each(|value| {
                hierarchy.structure.get_dictionary_mut(id)?.as_hashmap_mut().entry(LANG.to_vec()).or_insert_with(|| value.clone());
                Ok::<_, lopdf::Error>(())
            })
        })?;
        (self.children.len() != previous)
            .then(|| {
                self.elements.extend(hierarchy.kept.iter().copied());
                self.namespaces.extend(entry(hierarchy.structure, tree, NAMESPACES)?.map(Object::as_array).transpose()?.into_iter().flat_map(|namespaces| references(namespaces)));
                [(AF, &mut self.files), (PRONUNCIATION, &mut self.pronunciation)].into_iter().try_for_each(|(key, target)| {
                    target.extend(entry(hierarchy.structure, tree, key)?.map(Object::as_array).transpose()?.into_iter().flatten().cloned());
                    Ok::<_, lopdf::Error>(())
                })?;
                self.update_elements(&hierarchy.kept, hierarchy.structure, tree)
            })
            .transpose()?;

        let numbers = leaves(hierarchy.structure, tree.as_hashmap().get(PARENT_TREE), Kind::Numbers)
            .map(|leaf| {
                let Leaf { key, value, .. } = leaf?;
                key.as_i64().map(|key| (key, value))
            })
            .collect::<Result<HashMap<_, _>, _>>()?;
        let assignments = hierarchy
            .structure
            .objects
            .range(placement.objects.clone())
            .filter_map(|(&id, value)| match value {
                Object::Dictionary(holder) => Some((id, holder)),
                Object::Stream(stream) => Some((id, &stream.dict)),
                _ => None,
            })
            .flat_map(|(id, holder)| [STRUCT_PARENTS, STRUCT_PARENT].into_iter().filter(|&key| holder.has(key)).map(move |key| (id, holder, key)))
            .map(|(id, holder, key)| {
                let association = hierarchy
                    .associations
                    .contains(&(id, key))
                    .then(|| {
                        let value = entry(hierarchy.structure, holder, key)?.map(Object::as_i64).transpose()?;
                        value.and_then(|prior| numbers.get(&prior)).map(|object| parent(hierarchy.structure, &hierarchy.kept, object)).transpose().map(Option::flatten)
                    })
                    .transpose()?
                    .flatten();
                Ok::<_, lopdf::Error>((id, key, association))
            })
            .collect::<Result<Vec<_>, _>>()?;

        assignments.into_iter().try_for_each(|(id, key, association)| {
            let holder = dictionary_mut(hierarchy.structure.get_object_mut(id)?)?;
            let association = association
                .map(|value| {
                    let next = i64::try_from(self.numbers.len())?;
                    self.numbers.push((next, value));
                    Ok::<_, lopdf::Error>(Object::Integer(next))
                })
                .transpose()?;
            place(holder, key, association);
            Ok::<_, lopdf::Error>(())
        })
    }

    fn update_elements(&mut self, kept: &BTreeSet<ObjectId>, structure: &mut lopdf::Document, tree: &Dictionary) -> Result<(), lopdf::Error> {
        let empty = Dictionary::new();
        let roles = nested(structure, tree, &[ROLE_MAP])?.unwrap_or(&empty);
        let classes = nested(structure, tree, &[CLASS_MAP])?.unwrap_or(&empty);
        let role_names = new_names(roles, &self.roles)?;
        let class_names = new_names(classes, &self.classes)?;
        let names = kept
            .iter()
            .map(|&id| entry(structure, structure.get_dictionary(id)?, ID)?.map(|value| value.as_str().map(|name| (Cow::Borrowed(name), (id, name)))).transpose())
            .filter_map(Result::transpose)
            .collect::<Result<Vec<_>, _>>()?;

        let mut ids = BTreeMap::new();
        let existing = self.identifiers.keys().map(|name| Cow::Borrowed(name.as_slice()));
        let mut assigned = aliases(existing, names, |key, ordinal| Cow::Owned(suffix(key, ordinal)))
            .map(|entry| {
                let (alias, (id, name)) = entry?;
                ids.entry(name.to_vec()).or_insert_with(|| alias.to_vec());
                Ok::<_, lopdf::Error>((id, alias.into_owned()))
            })
            .collect::<Result<BTreeMap<_, _>, _>>()?;
        self.identifiers.extend(assigned.iter().map(|(&id, name)| (name.clone(), Object::Reference(id))));

        roles.iter().try_for_each(|(name, role)| {
            let target = resolved(structure, role)?.as_name()?;
            self.roles.set(role_names.get(name).unwrap_or(name).clone(), Object::Name(role_names.get(target).map_or(target, Vec::as_slice).to_vec()));
            Ok::<_, lopdf::Error>(())
        })?;
        classes.iter().try_for_each(|(name, class)| {
            self.classes.set(class_names.get(name).unwrap_or(name).clone(), attributes(structure, class, &ids)?);
            Ok::<_, lopdf::Error>(())
        })?;

        kept.iter().try_for_each(|&id| {
            let mut node = mem::take(structure.get_dictionary_mut(id)?);
            let namespace = node.as_hashmap().get(NS).filter(|value| !value.is_null()).map(Object::as_reference).transpose()?;
            self.namespaces.extend(namespace);
            let role = entry(structure, &node, S)?.map(|role| match namespace {
                Some(_) => role.clone(),
                None => named(role, &role_names),
            });
            let class = entry(structure, &node, C)?.map(|class| named(class, &class_names));
            let identifier = assigned.remove(&id).map(Object::string_literal);
            node.as_hashmap().get(PG).is_some_and(Object::is_null).then(|| node.remove(PG));
            let attrs = node.as_hashmap().get(A).map(|value| attributes(structure, value, &ids)).transpose()?;
            let referring =
                entry(structure, &node, REF)?.map(Object::as_array).transpose()?.map(|refs| references(refs).filter(|target| kept.contains(target)).map(Object::Reference).collect::<Vec<_>>());
            [(S, role), (C, class), (ID, identifier), (A, attrs), (REF, referring.filter(|refs| !refs.is_empty()).map(Object::Array))]
                .into_iter()
                .for_each(|(key, value)| place(&mut node, key, value));
            structure.set_object(id, node);
            Ok::<_, lopdf::Error>(())
        })
    }

    fn document(&self, structure: &mut lopdf::Document, root: ObjectId) -> Result<ObjectId, lopdf::Error> {
        let pdf2 = self
            .namespaces
            .iter()
            .find_map(|&id| {
                structure
                    .get_dictionary(id)
                    .and_then(|namespace| entry(structure, namespace, NS)?.map(decode_text_string).transpose())
                    .map(|namespace| (namespace.as_deref() == Some(PDF20)).then_some(id))
                    .transpose()
            })
            .transpose()?;
        let is_document = |node: &Dictionary| {
            let next = |&name: &&[u8]| match self.roles.as_hashmap().get(name)? {
                Object::Name(target) => Some(target.as_slice()),
                _ => None,
            };
            let namespace = nested(structure, node, &[NS])?.map(|fields| entry(structure, fields, NS)).transpose()?.flatten();
            let known = namespace.map(decode_text_string).transpose()?;
            let inherited = entry(structure, node, S)?.map(Object::as_name).transpose()?;
            let standard = match known.as_deref() {
                None => iter::successors(inherited, next).take(self.roles.len() + 1).last(),
                Some("http://iso.org/pdf/ssn" | PDF20) => inherited,
                Some(_) => None,
            };
            Ok::<_, lopdf::Error>(standard == Some(b"Document"))
        };
        let source_documents = self.children.iter().map(|&id| is_document(structure.get_dictionary(id)?).map(|document| (id, document))).collect::<Result<Vec<_>, _>>()?;
        match &source_documents {
            [(id, true)] => {
                let node = structure.get_dictionary_mut(*id)?;
                node.set(P, root);
                pdf2.into_iter().for_each(|namespace| {
                    node.set(S, "Document");
                    node.set(NS, namespace);
                });
                Ok(*id)
            }
            _ => {
                let id = structure.try_new_object_id()?;
                source_documents.into_iter().try_for_each(|(child, document)| {
                    let node = structure.get_dictionary_mut(child)?;
                    node.set(P, id);
                    document.then(|| node.set(S, Object::Name(PART.to_vec())));
                    Ok::<_, lopdf::Error>(())
                })?;
                let mut node = dictionary! { TYPE => Object::Name(STRUCT_ELEM.to_vec()), S => "Document", P => root, K => self.children.iter().copied().map(Object::Reference).collect::<Vec<_>>() };
                pdf2.into_iter().for_each(|namespace| node.set(NS, namespace));
                structure.set_object(id, node);
                Ok(id)
            }
        }
    }
}

struct Hierarchy<'assembly> {
    structure: &'assembly mut lopdf::Document,
    sheets: &'assembly HashSet<ObjectId>,
    annotations: HashSet<ObjectId>,
    associations: HashSet<(ObjectId, &'static [u8])>,
    path: HashSet<ObjectId>,
    kept: BTreeSet<ObjectId>,
}

impl Hierarchy<'_> {
    #[stacksafe::stacksafe]
    fn prune(&mut self, id: ObjectId, page: Option<bool>) -> Result<bool, lopdf::Error> {
        let sheets = self.sheets;
        let placed = |holder: &Dictionary, inherited: Option<bool>| match holder.as_hashmap().get(PG) {
            Some(Object::Reference(sheet)) => Some(sheets.contains(sheet)),
            Some(_) => Some(false),
            None => inherited,
        };
        self.path.insert(id).then_some(()).ok_or(lopdf::Error::ReferenceCycle(id))?;
        let node = self.structure.get_dictionary(id)?;
        let on_page = placed(node, page);
        let kept = match child_objects(self.structure, node)? {
            [] => on_page != Some(false),
            items => {
                let items = items.to_vec();
                let items = items
                    .into_iter()
                    .map(|item| {
                        let keep = match resolved(self.structure, &item)? {
                            Object::Null => false,
                            Object::Dictionary(holder) if holder.as_hashmap().get(OBJ).is_some_and(Object::is_null) => false,
                            value => {
                                let anchor = match value {
                                    Object::Dictionary(holder) => placed(holder, on_page),
                                    _ => on_page,
                                };
                                match child(self.structure, None, &item)? {
                                    Child::Element(element) => self.prune(element, on_page)?,
                                    Child::Inline(_) => anchor != Some(false),
                                    Child::Marked { stream, stream_owner, .. } if anchor == Some(true) => {
                                        self.associations.extend(iter::chain(stream, stream_owner).map(|owner| (owner, STRUCT_PARENTS)));
                                        true
                                    }
                                    Child::Object { object, .. } if anchor == Some(true) => self
                                        .placed_object(object)?
                                        .inspect(|&owner| {
                                            self.associations.insert((owner, STRUCT_PARENT));
                                        })
                                        .is_some(),
                                    Child::Marked { .. } | Child::Object { .. } => false,
                                }
                            }
                        };
                        Ok::<_, lopdf::Error>(keep.then_some(item))
                    })
                    .filter_map(Result::transpose)
                    .collect::<Result<Vec<_>, _>>()?;
                let kept = !items.is_empty();
                self.structure.get_dictionary_mut(id)?.set(K, items);
                kept
            }
        };
        self.path.remove(&id);
        kept.then(|| self.kept.insert(id));
        Ok(kept)
    }

    fn placed_object(&self, object: ObjectId) -> Result<Option<ObjectId>, lopdf::Error> {
        let reference = Object::Reference(object);
        let (id, target) = self.structure.dereference(&reference)?;
        Ok(match target {
            Object::Null => None,
            Object::Dictionary(node) if node.has_type(ANNOT) || (node.has(RECT) && node.has(SUBTYPE)) => id.filter(|id| self.annotations.contains(id)),
            _ => id,
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STRUCTURE_TREE]

pub(super) fn merge(assembly: &mut Assembly, catalogs: &[Dictionary], placements: &[Placement], structure_root: ObjectId) -> Result<Option<(Dictionary, HashSet<ObjectId>)>, lopdf::Error> {
    let mut merged = Tree::default();
    iter::zip(catalogs, placements).try_for_each(|(catalog, placement)| {
        let language = entry(&assembly.structure, catalog, LANG)?.cloned();
        nested(&assembly.structure, catalog, &[STRUCT_TREE_ROOT])?.cloned().map(|tree| merged.append(assembly, &tree, placement, language.as_ref())).transpose().map(|_| ())
    })?;

    (!merged.children.is_empty())
        .then(|| {
            let document = merged.document(&mut assembly.structure, structure_root)?;
            let next = i64::try_from(merged.numbers.len())?;
            let mut tree = dictionary! {
                TYPE => Object::Name(STRUCT_TREE_ROOT.to_vec()),
                K => document,
                PARENT_TREE => trees::numbers(Dictionary::new(), merged.numbers),
                PARENT_TREE_NEXT_KEY => next,
                ROLE_MAP => merged.roles,
                CLASS_MAP => merged.classes,
            };
            place(&mut tree, ID_TREE, trees::names(Dictionary::new(), merged.identifiers));
            [(NAMESPACES, merged.namespaces.into_iter().unique().map(Object::Reference).collect()), (AF, merged.files), (PRONUNCIATION, merged.pronunciation)]
                .into_iter()
                .filter(|(_, values)| !values.is_empty())
                .for_each(|(key, values)| tree.set(key, values));
            Ok((tree, merged.elements))
        })
        .transpose()
}

fn parent(structure: &lopdf::Document, kept: &BTreeSet<ObjectId>, object: &Object) -> Result<Option<Object>, lopdf::Error> {
    let retain = |item: &Object| match item {
        Object::Reference(id) if kept.contains(id) => Some(Object::Reference(*id)),
        _ => None,
    };
    Ok(match resolved(structure, object)? {
        Object::Array(items) => {
            let entries = items.iter().map(|item| retain(item).unwrap_or(Object::Null)).collect::<Vec<_>>();
            entries.iter().any(|item| !item.is_null()).then_some(Object::Array(entries))
        }
        _ => retain(object),
    })
}

// --- [ELEMENT_NAMES]

fn new_names(imported: &Dictionary, existing: &Dictionary) -> Result<BTreeMap<Vec<u8>, Vec<u8>>, lopdf::Error> {
    let names = imported.as_hashmap().keys().map(|key| (Cow::Borrowed(key.as_slice()), key));
    let taken = existing.as_hashmap().keys().map(|key| Cow::Borrowed(key.as_slice()));
    aliases(taken, names, |key, ordinal| Cow::Owned(suffix(key, ordinal)))
        .map(|entry| {
            Ok(match entry? {
                (Cow::Owned(alias), name) => Some((name.clone(), alias)),
                (Cow::Borrowed(_), _) => None,
            })
        })
        .filter_map(Result::transpose)
        .collect()
}

fn suffix(name: &[u8], ordinal: usize) -> Vec<u8> { iter::chain(name.iter().copied(), format!("_{ordinal}").bytes()).collect() }

fn named(value: &Object, names: &BTreeMap<Vec<u8>, Vec<u8>>) -> Object {
    let rename = |item: &Object| match item {
        Object::Name(name) => Object::Name(names.get(name).unwrap_or(name).clone()),
        _ => item.clone(),
    };
    match value {
        Object::Array(items) => Object::Array(items.iter().map(rename).collect()),
        _ => rename(value),
    }
}

fn attributes(structure: &lopdf::Document, source: &Object, identifiers: &BTreeMap<Vec<u8>, Vec<u8>>) -> Result<Object, lopdf::Error> {
    const HEADERS: &[u8] = b"Headers";
    let header = |item: &Object| {
        let name = resolved(structure, item)?.as_str()?;
        Ok::<_, lopdf::Error>(identifiers.get(name).cloned().map(Object::string_literal))
    };
    let rename = |value: &Object| match resolved(structure, value)? {
        Object::Dictionary(attrs) if matches!(entry(structure, attrs, O)?, Some(Object::Name(b"Table"))) => {
            let names = entry(structure, attrs, HEADERS)?.map(Object::as_array).transpose()?;
            let headers = names.into_iter().flatten().map(header).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
            let mut attrs = attrs.clone();
            place(&mut attrs, HEADERS, (!headers.is_empty()).then_some(Object::Array(headers)));
            Ok(Object::Dictionary(attrs))
        }
        _ => Ok(value.clone()),
    };
    match resolved(structure, source)? {
        Object::Array(items) => items.iter().map(rename).collect::<Result<Vec<_>, _>>().map(Object::Array),
        _ => rename(source),
    }
}
