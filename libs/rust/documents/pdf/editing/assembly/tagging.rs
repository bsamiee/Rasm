use core::{iter, slice};
use std::collections::{BTreeMap, BTreeSet, HashSet};

use hayro_syntax::object::dict::keys::{
    A, AF, ANNOT, C, CLASS_MAP, ID, ID_TREE, K, LANG, O, OBJ, OBJR, P, PARENT_TREE, PARENT_TREE_NEXT_KEY, PART, PG, RECT, REF, ROLE_MAP, S, STRUCT_ELEM, STRUCT_PARENT, STRUCT_PARENTS,
    STRUCT_TREE_ROOT, SUBTYPE, TYPE,
};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, decode_text_string, dictionary};

use super::placement::Placement;
use super::{Assembly, annotations};
use crate::objects::trees::{self, Kind, Leaf, leaves, unique};
use crate::objects::{entry, nested, place, references, resolved};

// --- [VALUES] --------------------------------------------------------------------------

const NAMESPACES: &[u8] = b"Namespaces";
const NS: &[u8] = b"NS";
const PDF17: &str = "http://iso.org/pdf/ssn";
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

struct Hierarchy<'assembly> {
    structure: &'assembly mut lopdf::Document,
    sheets: &'assembly HashSet<ObjectId>,
    annotations: BTreeSet<ObjectId>,
    associations: BTreeSet<(ObjectId, &'static [u8])>,
    path: HashSet<ObjectId>,
    kept: BTreeSet<ObjectId>,
}

impl Tree {
    fn append(&mut self, assembly: &mut Assembly, tree: &Dictionary, placement: &Placement, language: Option<&Object>) -> Result<(), lopdf::Error> {
        let structure = &mut assembly.structure;
        let annotated = placement.originals.iter().map(|&page| annotations(structure, page)).flatten_ok().collect::<Result<BTreeSet<_>, _>>()?;
        let mut hierarchy = Hierarchy { structure, sheets: &assembly.held, annotations: annotated, associations: BTreeSet::new(), path: HashSet::new(), kept: BTreeSet::new() };
        let top = children(hierarchy.structure, tree)?.map_or_else(Vec::new, |children| references(children).collect());
        let children = top.into_iter().map(|id| {
            hierarchy.prune(id, None)?.then(|| {
                let node = hierarchy.structure.get_dictionary_mut(id)?;
                language.map(|language| node.as_hashmap_mut().entry(LANG.to_vec()).or_insert_with(|| language.clone()));
                Ok::<_, lopdf::Error>(id)
            }).transpose()
        }).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
        (!children.is_empty()).then(|| {
            self.children.extend(children);
            self.elements.extend(hierarchy.kept.iter().copied());
            self.namespaces.extend(entry(hierarchy.structure, tree, NAMESPACES)?.map(Object::as_array).transpose()?.into_iter().flat_map(|namespaces| references(namespaces)));
            [(AF, &mut self.files), (PRONUNCIATION, &mut self.pronunciation)].into_iter().try_for_each(|(key, target)| {
                target.extend(entry(hierarchy.structure, tree, key)?.map(Object::as_array).transpose()?.into_iter().flatten().cloned());
                Ok::<_, lopdf::Error>(())
            })?;
            self.update_elements(&hierarchy.kept, hierarchy.structure, tree)
        }).transpose()?;
        let numbers = leaves(hierarchy.structure, tree.as_hashmap().get(PARENT_TREE), Kind::Numbers)
            .map(|leaf| {
                let Leaf { key, value, .. } = leaf?;
                key.as_i64().map(|key| (key, value))
            })
            .collect::<Result<BTreeMap<_, _>, _>>()?;
        let parents = placement.originals.iter().map(|&id| (id, STRUCT_PARENTS)).chain(hierarchy.associations).collect::<BTreeSet<_>>();
        let assignments = hierarchy.structure.objects.range(placement.objects.clone()).filter_map(|(&id, value)| match value {
            Object::Dictionary(holder) => Some((id, holder)),
            Object::Stream(stream) => Some((id, &stream.dict)),
            _ => None,
        }).flat_map(|(id, holder)| [STRUCT_PARENTS, STRUCT_PARENT].into_iter().filter(|&key| holder.has(key)).map(move |key| (id, holder, key))).map(|(id, holder, key)| {
            let association = parents.contains(&(id, key)).then(|| {
                let value = entry(hierarchy.structure, holder, key)?.map(Object::as_i64).transpose()?;
                value.and_then(|prior| numbers.get(&prior)).map(|object| parent(hierarchy.structure, &hierarchy.kept, object)).transpose().map(Option::flatten)
            }).transpose()?.flatten();
            Ok::<_, lopdf::Error>((id, key, association))
        }).collect::<Result<Vec<_>, _>>()?;
        assignments.into_iter().try_for_each(|(id, key, association)| {
            let object = hierarchy.structure.get_object_mut(id)?;
            let holder = match object { Object::Stream(stream) => &mut stream.dict, _ => object.as_dict_mut()? };
            let association = association.map(|value| {
                let next = i64::try_from(self.numbers.len())?;
                self.numbers.push((next, value));
                Ok::<_, lopdf::Error>(Object::Integer(next))
            }).transpose()?;
            place(holder, key, association);
            Ok::<_, lopdf::Error>(())
        })
    }

    fn document(&self, structure: &mut lopdf::Document, root: ObjectId) -> Result<ObjectId, lopdf::Error> {
        let pdf2 = self.namespaces.iter().find_map(|&id| {
            structure.get_dictionary(id).and_then(|namespace| entry(structure, namespace, NS)?.map(decode_text_string).transpose())
                .map(|namespace| (namespace.as_deref() == Some(PDF20)).then_some(id)).transpose()
        }).transpose()?;
        let document = |node: &Dictionary| {
            let known = nested(structure, node, &[NS])?.map(|namespace| entry(structure, namespace, NS)?.map(decode_text_string).transpose()).transpose()?.flatten();
            let inherited = entry(structure, node, S)?.map(Object::as_name).transpose()?;
            let standard = match known.as_deref() {
                None => iter::successors(inherited, |name| self.roles.as_hashmap().get(*name).and_then(|value| value.as_name().ok())).take(self.roles.len() + 1).last(),
                Some(PDF17 | PDF20) => inherited,
                Some(_) => None,
            };
            Ok::<_, lopdf::Error>(standard == Some(b"Document"))
        };
        let source_documents = self.children.iter().map(|&id| document(structure.get_dictionary(id)?).map(|document| (id, document))).collect::<Result<Vec<_>, _>>()?;
        match source_documents.as_slice() {
            [(id, true)] => {
                let node = structure.get_dictionary_mut(*id)?;
                node.set(P, root);
                pdf2.map(|namespace| {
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
                pdf2.map(|namespace| node.set(NS, namespace));
                structure.set_object(id, node);
                Ok(id)
            }
        }
    }

    fn update_elements(&mut self, kept: &BTreeSet<ObjectId>, structure: &mut lopdf::Document, tree: &Dictionary) -> Result<(), lopdf::Error> {
        let roles = nested(structure, tree, &[ROLE_MAP])?.cloned().unwrap_or_default();
        let classes = nested(structure, tree, &[CLASS_MAP])?.cloned().unwrap_or_default();
        let role_names = new_names(&roles, &self.roles)?;
        let class_names = new_names(&classes, &self.classes)?;
        let mut ids = BTreeMap::new();
        let assigned = kept.iter().map(|&id| {
            let node = structure.get_dictionary(id)?;
            entry(structure, node, ID)?.map(|id| id.as_str().map(<[u8]>::to_vec)).transpose()?.map(|name| {
                let assigned = unique(&name, |key| self.identifiers.contains_key(key), |key, ordinal| suffix(key, ordinal))?;
                self.identifiers.insert(assigned.clone(), Object::Reference(id));
                ids.entry(name).or_insert_with(|| assigned.clone());
                Ok::<_, lopdf::Error>((id, assigned))
            }).transpose()
        }).filter_map(Result::transpose).collect::<Result<BTreeMap<_, _>, _>>()?;
        roles.iter().try_for_each(|(name, role)| {
            self.roles.set(role_names[name].clone(), named(resolved(structure, role)?, &role_names));
            Ok::<_, lopdf::Error>(())
        })?;
        classes.iter().try_for_each(|(name, class)| {
            self.classes.set(class_names[name].clone(), attributes(structure, class, &ids)?);
            Ok::<_, lopdf::Error>(())
        })?;
        kept.iter().try_for_each(|&id| {
            let mut node = structure.get_dictionary(id)?.clone();
            let namespace = node.as_hashmap().get(NS).filter(|value| !value.is_null()).map(Object::as_reference).transpose()?;
            self.namespaces.extend(namespace);
            let role = entry(structure, &node, S)?.map(|role| match namespace {
                Some(_) => role.clone(),
                None => named(role, &role_names),
            });
            let class = entry(structure, &node, C)?.map(|class| named(class, &class_names));
            let identifier = assigned.get(&id).cloned().map(Object::string_literal);
            node.as_hashmap().get(PG).is_some_and(Object::is_null).then(|| node.remove(PG));
            let attrs = node.as_hashmap().get(A).map(|value| attributes(structure, value, &ids)).transpose()?;
            let referring = entry(structure, &node, REF)?.map(Object::as_array).transpose()?.map(|refs| references(refs).filter(|target| kept.contains(target)).map(Object::Reference).collect::<Vec<_>>());
            [(S, role), (C, class), (ID, identifier), (A, attrs), (REF, referring.filter(|refs| !refs.is_empty()).map(Object::Array))]
                .into_iter().for_each(|(key, value)| place(&mut node, key, value));
            structure.set_object(id, node);
            Ok::<_, lopdf::Error>(())
        })
    }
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
        let kids = children(self.structure, node)?.map(<[Object]>::to_vec);
        let kept = match kids {
            None => on_page != Some(false),
            Some(items) => {
                let items = items.into_iter().map(|item| {
                    let keep = match (&item, resolved(self.structure, &item)?) {
                        (_, Object::Integer(_)) => on_page == Some(true),
                        (_, Object::Dictionary(reference)) if reference.has_type(b"MCR") && placed(reference, on_page) == Some(true) => {
                            self.associations.extend([b"Stm".as_slice(), b"StmOwn"].into_iter().filter_map(|key| match reference.as_hashmap().get(key) {
                                Some(Object::Reference(stream)) => Some((*stream, STRUCT_PARENTS)),
                                _ => None,
                            }));
                            true
                        }
                        (_, Object::Dictionary(reference)) if reference.has_type(OBJR) && placed(reference, on_page) == Some(true) => {
                            self.placed_object(reference)?.map(|id| self.associations.insert((id, STRUCT_PARENT))).is_some()
                        }
                        (_, Object::Dictionary(reference)) if reference.has_type(b"MCR") || reference.has_type(OBJR) => false,
                        (Object::Reference(element), Object::Dictionary(_)) => self.prune(*element, on_page)?,
                        _ => false,
                    };
                    Ok::<_, lopdf::Error>(keep.then_some(item))
                }).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()?;
                let kept = !items.is_empty();
                self.structure.get_dictionary_mut(id)?.set(K, items);
                kept
            }
        };
        self.path.remove(&id);
        kept.then(|| self.kept.insert(id));
        Ok(kept)
    }

    fn placed_object(&self, reference: &Dictionary) -> Result<Option<ObjectId>, lopdf::Error> {
        reference.as_hashmap().get(OBJ).map(|value| {
            let (id, target) = self.structure.dereference(value)?;
            Ok(match target {
                Object::Null => None,
                Object::Dictionary(node) if node.has_type(ANNOT) || (node.has(RECT) && node.has(SUBTYPE)) => id.filter(|id| self.annotations.contains(id)),
                _ => id,
            })
        }).transpose().map(Option::flatten)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn merge(assembly: &mut Assembly, catalogs: &[Dictionary], placements: &[Placement], structure_root: ObjectId) -> Result<Option<(Dictionary, HashSet<ObjectId>)>, lopdf::Error> {
    let mut merged = Tree::default();
    iter::zip(catalogs, placements).try_for_each(|(catalog, placement)| {
        let language = entry(&assembly.structure, catalog, LANG)?.cloned();
        nested(&assembly.structure, catalog, &[STRUCT_TREE_ROOT])?.cloned().map(|tree| merged.append(assembly, &tree, placement, language.as_ref())).transpose().map(|_| ())
    })?;

    (!merged.children.is_empty()).then(|| {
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
            .into_iter().filter(|(_, values)| !values.is_empty()).for_each(|(key, values)| tree.set(key, values));
        Ok((tree, merged.elements))
    }).transpose()
}

fn children<'tree>(structure: &'tree lopdf::Document, node: &'tree Dictionary) -> Result<Option<&'tree [Object]>, lopdf::Error> {
    let raw = node.as_hashmap().get(K);
    Ok(match raw.map(|value| resolved(structure, value)).transpose()? {
        None | Some(Object::Null) => None,
        Some(Object::Array(items)) => Some(items.as_slice()),
        Some(Object::Dictionary(_)) => raw.map(slice::from_ref),
        Some(single) => Some(slice::from_ref(single)),
    })
}

fn parent(structure: &lopdf::Document, kept: &BTreeSet<ObjectId>, object: &Object) -> Result<Option<Object>, lopdf::Error> {
    let retain = |item: &Object| matches!(item, Object::Reference(id) if kept.contains(id));
    Ok(match resolved(structure, object)? {
        Object::Array(items) => items.iter().any(retain).then(|| Object::Array(items.iter().map(|item| retain(item).then(|| item.clone()).unwrap_or(Object::Null)).collect())),
        _ => retain(object).then(|| object.clone()),
    })
}

fn new_names(imported: &Dictionary, existing: &Dictionary) -> Result<BTreeMap<Vec<u8>, Vec<u8>>, lopdf::Error> {
    let mut assigned = HashSet::new();
    imported.iter().map(|(key, _)| {
        let renamed = unique(key, |candidate| existing.has(candidate) || assigned.contains(candidate) || (candidate != key && imported.has(candidate)), |key, ordinal| suffix(key, ordinal))?;
        assigned.insert(renamed.clone());
        Ok((key.clone(), renamed))
    }).collect()
}

fn suffix(name: &[u8], ordinal: usize) -> Vec<u8> { iter::chain(name.iter().copied(), format!("_{ordinal}").bytes()).collect() }

fn named(value: &Object, names: &BTreeMap<Vec<u8>, Vec<u8>>) -> Object {
    match value {
        Object::Name(name) => Object::Name(names.get(name).unwrap_or(name).clone()),
        Object::Array(items) => Object::Array(items.iter().map(|item| match item {
            Object::Name(name) => Object::Name(names.get(name).unwrap_or(name).clone()),
            _ => item.clone(),
        }).collect()),
        _ => value.clone(),
    }
}

fn attributes(structure: &lopdf::Document, value: &Object, identifiers: &BTreeMap<Vec<u8>, Vec<u8>>) -> Result<Object, lopdf::Error> {
    const HEADERS: &[u8] = b"Headers";
    let rename = |value: &Object| match resolved(structure, value)? {
        Object::Dictionary(attrs) if matches!(entry(structure, attrs, O)?, Some(Object::Name(b"Table"))) => {
            let mut attrs = attrs.clone();
            let headers = entry(structure, &attrs, HEADERS)?.map(Object::as_array).transpose()?.map(|values| {
                values.iter().map(|name| resolved(structure, name)?.as_str().map(|name| identifiers.get(name).map(|name| Object::string_literal(name.clone())))).filter_map(Result::transpose).collect::<Result<Vec<_>, _>>()
            }).transpose()?;
            place(&mut attrs, HEADERS, headers.filter(|headers| !headers.is_empty()).map(Object::Array));
            Ok(Object::Dictionary(attrs))
        }
        _ => Ok(value.clone()),
    };
    match resolved(structure, value)? {
        Object::Array(items) => items.iter().map(rename).collect::<Result<Vec<_>, _>>().map(Object::Array),
        _ => rename(value),
    }
}
