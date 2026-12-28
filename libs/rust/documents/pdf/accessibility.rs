use core::cell::OnceCell;
use core::{iter, mem};
use std::collections::hash_map::Entry;
use std::collections::{BTreeMap, HashMap, HashSet};

use hayro_syntax::object::dict::keys::{
    A, ACTUAL_TEXT, ALT, C, E, K, LANG, MCID, NUMS, OBJ, OBJR, P, PARENT_TREE, PG, R, ROOT, S, STRUCT_ELEM, STRUCT_PARENT, STRUCT_PARENTS, STRUCT_TREE_ROOT, T, TYPE,
};
use lopdf::{Dictionary, Object, ObjectId, dictionary};

use crate::objects::trees::{Kind, Slot, leaves};
use crate::objects::{entry, place, resolved};
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Child<'document> {
    Element(ObjectId),
    Inline(&'document Dictionary),
    Marked {
        page: Option<ObjectId>,
        stream: Option<ObjectId>,
        stream_owner: Option<ObjectId>,
        mcid: u32,
    },
    Object {
        page: Option<ObjectId>,
        object: ObjectId,
    },
}

#[derive(Debug)]
pub struct Element<'document> {
    pub parent: Option<ObjectId>,
    pub properties: &'document Dictionary,
    pub children: Vec<Child<'document>>,
}

#[derive(derive_more::Debug)]
pub struct Tree<'document> {
    document: &'document Document,
    #[debug(skip)]
    structure: &'document lopdf::Document,
    root: ObjectId,
    catalog: Option<&'document Dictionary>,
    properties: &'document Dictionary,
    roots: Vec<Child<'document>>,
    elements: HashMap<ObjectId, Element<'document>>,
}

#[derive(Debug)]
pub enum Change {
    Properties { element: ObjectId, patch: Dictionary },
    Order { parent: Option<ObjectId>, positions: Vec<usize> },
    Move { element: ObjectId, parent: ObjectId, slot: usize },
    Transfer { from: (ObjectId, usize), to: (ObjectId, usize) },
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum RemediationError {
    #[error(transparent)]
    Pdf(#[from] PdfError),
    #[error(transparent)]
    Structure(#[from] lopdf::Error),
    #[error("object {0:?} is outside the structure tree")]
    Element(ObjectId),
    #[error("structure element {0:?} occurs more than once in the tree")]
    Repeated(ObjectId),
    #[error("invalid order or child position under {0:?}")]
    Order(Option<ObjectId>),
    #[error("placing structure element {element:?} under {parent:?} creates a cycle")]
    Cycle { element: ObjectId, parent: ObjectId },
    #[error("invalid /{key} property patch for structure element {element:?}")]
    Property { element: ObjectId, key: String },
    #[error("child {index} of structure element {element:?} names no transferable content item")]
    Content { element: ObjectId, index: usize },
    #[error("parent-tree key {key} does not identify the content item under structure element {element:?}")]
    Owner { element: ObjectId, key: i64 },
}

struct Draft<'tree, 'document> {
    tree: &'tree Tree<'document>,
    objects: BTreeMap<ObjectId, Object>,
    parents: HashMap<ObjectId, ObjectId>,
    number_slots: OnceCell<ParentSlots>,
}

struct ParentSlots {
    slots: HashMap<i64, Slot>,
    shared: HashSet<ObjectId>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

pub fn tree(document: &Document) -> Result<Option<Tree<'_>>, RemediationError> {
    let structure = document.structure()?;
    let (catalog, properties) = structure.dereference(structure.trailer.get(ROOT)?)?;
    let catalog_id = catalog.ok_or(lopdf::Error::ObjectIdMismatch)?;
    let catalog = properties.as_dict()?;
    let root = catalog.as_hashmap().get(STRUCT_TREE_ROOT).map(|value| structure.dereference(value)).transpose()?;
    let Some((id, value)) = root.filter(|(_, value)| !value.is_null()) else { return Ok(None) };
    let properties = value.as_dict()?;
    let roots = children(structure, properties)?;
    let mut pending = edges(&roots, None).collect::<Vec<_>>();
    let mut elements = HashMap::new();
    iter::from_fn(|| {
        let (id, parent) = pending.pop()?;
        let result = match elements.entry(id) {
            Entry::Vacant(slot) => structure.get_dictionary(id).and_then(|properties| {
                let children = children(structure, properties)?;
                pending.extend(edges(&children, Some(id)));
                slot.insert(Element { parent, properties, children });
                Ok(())
            }).map_err(RemediationError::from),
            Entry::Occupied(_) => Err(RemediationError::Repeated(id)),
        };
        Some(result)
    }).collect::<Result<(), _>>()?;
    Ok(Some(Tree { document, structure, root: id.unwrap_or(catalog_id), catalog: id.is_none().then_some(catalog), properties, roots, elements }))
}

impl<'document> Tree<'document> {
    #[must_use]
    pub fn roots(&self) -> &[Child<'document>] { &self.roots }

    #[must_use]
    pub fn get(&self, id: ObjectId) -> Option<&Element<'document>> { self.elements.get(&id) }

    pub fn reading_order(&self) -> impl Iterator<Item = (Option<ObjectId>, &Child<'document>)> {
        let mut pending = vec![(None, self.roots.iter())];
        iter::from_fn(move || {
            let (parent, child) = iter::from_fn(|| {
                let (parent, children) = pending.last_mut()?;
                match children.next() {
                    Some(child) => Some(Some((*parent, child))),
                    None => pending.pop().is_some().then_some(None),
                }
            }).flatten().next()?;
            self.element_children(child).into_iter().for_each(|state| pending.push(state));
            Some((parent, child))
        })
    }

    pub fn revise(&self, changes: impl IntoIterator<Item = Change>) -> Result<Document, RemediationError> {
        let mut draft = Draft { tree: self, objects: BTreeMap::new(), parents: HashMap::new(), number_slots: OnceCell::new() };
        changes.into_iter().try_for_each(|change| draft.apply(change))?;
        let objects = draft.objects.into_iter().map(|(id, value)| {
            let value = match self.catalog.filter(|_| id == self.root) {
                Some(catalog) => {
                    let mut catalog = catalog.clone();
                    catalog.set(STRUCT_TREE_ROOT, value);
                    Object::Dictionary(catalog)
                }
                None => value,
            };
            (id, value)
        });
        Ok(self.document.revised(objects)?)
    }

    fn dictionary(&self, id: ObjectId) -> Result<&'document Dictionary, RemediationError> {
        match id == self.root {
            true => Ok(self.properties),
            false => self.get(id).map(|element| element.properties).ok_or(RemediationError::Element(id)),
        }
    }

    fn element_children(&self, child: &Child<'document>) -> Option<(Option<ObjectId>, core::slice::Iter<'_, Child<'document>>)> {
        match child {
            Child::Element(id) => self.get(*id).map(|element| (Some(*id), element.children.iter())),
            _ => None,
        }
    }
}

pub(crate) fn child_objects<'held>(structure: &'held lopdf::Document, properties: &'held Dictionary) -> Result<&'held [Object], lopdf::Error> {
    let Some(value) = properties.as_hashmap().get(K) else { return Ok(&[]) };
    Ok(match resolved(structure, value)? {
        Object::Array(items) => items,
        Object::Null => &[],
        _ => core::slice::from_ref(value),
    })
}

fn children<'held>(structure: &'held lopdf::Document, properties: &'held Dictionary) -> Result<Vec<Child<'held>>, lopdf::Error> {
    let page = reference(properties, PG)?;
    child_objects(structure, properties)?.iter().map(|value| child(structure, page, value)).collect()
}

pub(crate) fn child<'held>(structure: &'held lopdf::Document, page: Option<ObjectId>, value: &'held Object) -> Result<Child<'held>, lopdf::Error> {
    let (id, value) = structure.dereference(value)?;
    match value {
        Object::Integer(mcid) => Ok(Child::Marked { page, stream: None, stream_owner: None, mcid: u32::try_from(*mcid)? }),
        _ => {
            let child = value.as_dict()?;
            let on = || reference(child, PG).map(|page_override| page_override.or(page));
            match entry(structure, child, TYPE)?.map(Object::as_name).transpose()? {
                Some(b"MCR") => Ok(Child::Marked {
                    page: on()?,
                    stream: reference(child, b"Stm")?,
                    stream_owner: reference(child, b"StmOwn")?,
                    mcid: u32::try_from(child.get_deref(MCID, structure)?.as_i64()?)?,
                }),
                Some(OBJR) => Ok(Child::Object { page: on()?, object: child.get(OBJ)?.as_reference()? }),
                None | Some(STRUCT_ELEM) => match id {
                    Some(id) => Ok(Child::Element(id)),
                    None if child_objects(structure, child)?.is_empty() => Ok(Child::Inline(child)),
                    None => Err(lopdf::Error::Syntax("an inline structure element cannot own children through an indirect parent link".to_owned())),
                },
                Some(_) => Err(lopdf::Error::Syntax("invalid structure child dictionary".to_owned())),
            }
        }
    }
}

fn reference(properties: &Dictionary, key: &[u8]) -> Result<Option<ObjectId>, lopdf::Error> {
    properties.as_hashmap().get(key).filter(|value| !value.is_null()).map(Object::as_reference).transpose()
}

fn edges(children: &[Child<'_>], parent: Option<ObjectId>) -> impl DoubleEndedIterator<Item = (ObjectId, Option<ObjectId>)> {
    children.iter().rev().filter_map(move |child| match child { Child::Element(id) => Some((*id, parent)), _ => None })
}

// --- [REVISION]

impl Draft<'_, '_> {
    fn apply(&mut self, change: Change) -> Result<(), RemediationError> {
        match change {
            Change::Properties { element, patch } => {
                let tree = self.tree;
                tree.get(element).ok_or(RemediationError::Element(element))?;
                let properties = stage(tree, &mut self.objects, element)?.as_dict_mut()?;
                patch.into_iter().try_for_each(|(key, object)| {
                    let value = resolved(tree.structure, &object)?;
                    let remove = value.is_null();
                    permitted(tree, &key, &object, value)?.then(|| place(properties, &key, (!remove).then_some(object)))
                        .ok_or_else(|| RemediationError::Property { element, key: String::from_utf8_lossy(&key).into_owned() })
                })
            }
            Change::Order { parent, positions } => {
                let id = parent.unwrap_or(self.tree.root);
                self.install(id, ordered(self.children(id)?, positions).ok_or(RemediationError::Order(parent))?)
            }
            Change::Move { element, parent, slot } => self.reparent(element, parent, slot),
            Change::Transfer { from, to } => self.transfer(from, to),
        }
    }

    fn parent(&self, id: ObjectId) -> Option<ObjectId> {
        self.parents.get(&id).copied().or_else(|| self.tree.get(id).map(|element| element.parent.unwrap_or(self.tree.root)))
    }

    fn reparent(&mut self, element: ObjectId, parent: ObjectId, slot: usize) -> Result<(), RemediationError> {
        let source = self.parent(element).ok_or(RemediationError::Element(element))?;
        self.tree.get(parent).ok_or(RemediationError::Element(parent))?;
        (!iter::successors(Some(parent), |&ancestor| self.parent(ancestor)).any(|ancestor| ancestor == element))
            .then_some(()).ok_or(RemediationError::Cycle { element, parent })?;
        let mut children = self.children(source)?.to_vec();
        let position = children.iter().enumerate().find_map(|(index, object)| match self.tree.structure.dereference(object) {
            Err(error) => Some(Err(error)),
            Ok((id, _)) => (id == Some(element)).then_some(Ok(index)),
        }).transpose()?.ok_or(RemediationError::Element(element))?;
        let child = children.remove(position);
        self.splice(source, children, (parent, slot), child)?;
        (source != parent).then(|| -> Result<(), RemediationError> {
            stage(self.tree, &mut self.objects, element)?.as_dict_mut()?.set(P, parent);
            self.parents.insert(element, parent);
            Ok(())
        }).transpose().map(|_| ())
    }

    fn transfer(&mut self, (source, index): (ObjectId, usize), (destination, slot): (ObjectId, usize)) -> Result<(), RemediationError> {
        let tree = self.tree;
        let structure = tree.structure;
        let from = tree.get(source).ok_or(RemediationError::Element(source))?;
        let to = tree.get(destination).ok_or(RemediationError::Element(destination))?;
        let mut children = self.children(source)?.to_vec();
        let missing = RemediationError::Content { element: source, index };
        (index < children.len()).then_some(()).ok_or(missing)?;
        let value = children.remove(index);
        let source_page = reference(from.properties, PG)?;
        let content = child(structure, source_page, &value)?;
        let (page, owner, mcid) = match content {
            Child::Marked { page: Some(page), stream, mcid, .. } => Ok((page, stream.unwrap_or(page), Some(usize::try_from(mcid).map_err(lopdf::Error::from)?))),
            Child::Object { page: Some(page), object } => Ok((page, object, None)),
            _ => Err(RemediationError::Content { element: source, index }),
        }?;
        let value = match source == destination {
            true => value,
            false => {
                let key = match structure.get_object(owner)? {
                    Object::Stream(stream) => &stream.dict,
                    object => object.as_dict()?,
                }.get_deref(mcid.map_or(STRUCT_PARENT, |_| STRUCT_PARENTS), structure)?.as_i64()?;
                self.set_owner(key, mcid, source, destination)?;
                match (Some(page) == reference(to.properties, PG)?, resolved(structure, &value)?) {
                    (true, _) => value,
                    (false, Object::Integer(mcid)) => Object::Dictionary(dictionary! { TYPE => "MCR", PG => page, MCID => *mcid }),
                    (false, Object::Dictionary(dictionary)) if reference(dictionary, PG)?.is_none() => {
                        let mut remapped = dictionary.clone();
                        remapped.set(PG, page);
                        Object::Dictionary(remapped)
                    }
                    (false, _) => value,
                }
            }
        };
        self.splice(source, children, (destination, slot), value)
    }

    fn splice(&mut self, source: ObjectId, mut remaining: Vec<Object>, (destination, slot): (ObjectId, usize), value: Object) -> Result<(), RemediationError> {
        let mut children = match source == destination {
            true => mem::take(&mut remaining),
            false => self.children(destination)?.to_vec(),
        };
        (slot <= children.len()).then(|| children.insert(slot, value)).ok_or(RemediationError::Order(Some(destination)))?;
        (source != destination).then(|| self.install(source, remaining)).transpose()?;
        self.install(destination, children)
    }

    fn children(&self, id: ObjectId) -> Result<&[Object], RemediationError> {
        let properties = match self.objects.get(&id) {
            Some(value) => value.as_dict()?,
            None => self.tree.dictionary(id)?,
        };
        Ok(child_objects(self.tree.structure, properties)?)
    }

    fn install(&mut self, id: ObjectId, mut children: Vec<Object>) -> Result<(), RemediationError> {
        (self.children(id)? != children).then(|| {
            let original = self.tree.dictionary(id)?;
            let value = match (child_objects(self.tree.structure, original)? == children, children.len()) {
                (true, _) => original.as_hashmap().get(K).cloned(),
                (false, 0 | 1) => children.pop(),
                (false, _) => Some(Object::Array(children)),
            };
            place(stage(self.tree, &mut self.objects, id)?.as_dict_mut()?, K, value);
            Ok(())
        }).transpose().map(|_| ())
    }

    fn set_owner(&mut self, key: i64, mcid: Option<usize>, source: ObjectId, destination: ObjectId) -> Result<(), RemediationError> {
        let structure = self.tree.structure;
        let parents = self.number_slots.get_or_try_init(|| number_slots(structure, self.tree.properties.get(PARENT_TREE)?))?;
        let Slot { leaf, list, index } = *parents.slots.get(&key).ok_or(RemediationError::Owner { element: source, key })?;
        let shared = &parents.shared;
        let objects = &mut self.objects;
        let tree = self.tree;
        let list = match (leaf, list) {
            (_, Some(id)) => stage(tree, objects, id)?.as_array_mut()?,
            (Some(id), None) => stage(tree, objects, id)?.as_dict_mut()?.get_mut(NUMS)?.as_array_mut()?,
            (None, None) => stage(tree, objects, tree.root)?.as_dict_mut()?.get_mut(PARENT_TREE)?.as_dict_mut()?.get_mut(NUMS)?.as_array_mut()?,
        };
        let value = list.get_mut(index).ok_or(RemediationError::Owner { element: source, key })?;
        let edit = |owner: Option<&mut Object>| {
            let owner = owner.ok_or(RemediationError::Owner { element: source, key })?;
            (structure.dereference(owner)?.0 == Some(source)).then(|| *owner = Object::Reference(destination))
                .ok_or(RemediationError::Owner { element: source, key })
        };
        match mcid {
            None => edit(Some(value)),
            Some(mcid) => match structure.dereference(value)? {
                (Some(id), owner) if shared.contains(&id) => {
                    let mut detached = owner.as_array()?.clone();
                    edit(detached.get_mut(mcid))?;
                    *value = Object::Array(detached);
                    Ok(())
                }
                (Some(id), _) => edit(stage(tree, objects, id)?.as_array_mut()?.get_mut(mcid)),
                (None, _) => edit(value.as_array_mut()?.get_mut(mcid)),
            },
        }
    }
}

fn stage<'draft>(tree: &Tree<'_>, objects: &'draft mut BTreeMap<ObjectId, Object>, id: ObjectId) -> Result<&'draft mut Object, lopdf::Error> {
    Ok(match objects.entry(id) {
        std::collections::btree_map::Entry::Occupied(staged) => staged.into_mut(),
        std::collections::btree_map::Entry::Vacant(staged) => {
            let original = match id == tree.root {
                true => Object::Dictionary(tree.properties.clone()),
                false => tree.structure.get_object(id)?.clone(),
            };
            staged.insert(original)
        }
    })
}

fn permitted(tree: &Tree<'_>, key: &[u8], object: &Object, value: &Object) -> Result<bool, lopdf::Error> {
    Ok(match (key, value) {
        (S | b"PhoneticAlphabet", Object::Name(name)) => !name.is_empty(),
        (ACTUAL_TEXT | ALT | E | LANG | T | b"Phoneme", Object::String(..) | Object::Null)
        | (A, Object::Dictionary(_) | Object::Array(_) | Object::Stream(_) | Object::Null)
        | (C, Object::Name(_) | Object::Array(_) | Object::Null)
        | (b"NS" | b"Ref" | b"PhoneticAlphabet", Object::Null)
        | (R, Object::Integer(0..) | Object::Null) => true,
        (b"NS", Object::Dictionary(_)) => {
            let id = object.as_reference()?;
            entry(tree.structure, tree.properties, b"Namespaces")?.map(Object::as_array).transpose()?.into_iter().flatten()
                .any(|namespace| namespace.as_reference().is_ok_and(|reference| reference == id))
        }
        (b"Ref", Object::Array(values)) => values.iter().all(|reference| reference.as_reference().is_ok_and(|id| tree.get(id).is_some())),
        _ => false,
    })
}

fn ordered(children: &[Object], positions: Vec<usize>) -> Option<Vec<Object>> {
    (positions.len() == children.len()).then_some(())?;
    let mut picked = vec![false; children.len()];
    positions.into_iter().map(|index| {
        picked.get_mut(index).filter(|seen| !**seen).map(|seen| mem::replace(seen, true)).map(|_| children[index].clone())
    }).collect()
}

fn number_slots(structure: &lopdf::Document, root: &Object) -> Result<ParentSlots, lopdf::Error> {
    let mut slots = HashMap::new();
    let mut seen = HashSet::new();
    let mut shared = HashSet::new();
    leaves(structure, Some(root), Kind::Numbers).try_for_each(|entry| {
        let entry = entry?;
        slots.insert(entry.key.as_i64()?, entry.slot);
        match structure.dereference(entry.value) {
            Ok((Some(id), Object::Array(_))) if !seen.insert(id) => { shared.insert(id); }
            _ => (),
        }
        Ok::<_, lopdf::Error>(())
    })?;
    Ok(ParentSlots { slots, shared })
}
