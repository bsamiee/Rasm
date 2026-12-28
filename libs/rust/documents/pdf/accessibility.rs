use core::cell::OnceCell;
use core::iter;
use std::collections::{BTreeMap, HashMap, HashSet};

use hayro_syntax::object::dict::keys::{
    A, ACTUAL_TEXT, ALT, C, E, K, LANG, MCID, NUMS, OBJ, OBJR, P, PARENT_TREE, PG, R, ROOT, S, STRUCT_ELEM, STRUCT_PARENT, STRUCT_PARENTS, STRUCT_TREE_ROOT, T, TYPE,
};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, dictionary};

use crate::objects::trees::{Kind, Slot, leaves};
use crate::objects::{dictionary, entry, place, resolved};
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [STRUCTURE]

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Child<'document> {
    Element(ObjectId),
    Inline(&'document Dictionary),
    Marked { page: Option<ObjectId>, stream: Option<ObjectId>, stream_owner: Option<ObjectId>, mcid: u32 },
    Object { page: Option<ObjectId>, object: ObjectId },
}

impl Child<'_> {
    const fn element(&self) -> Option<ObjectId> {
        match self {
            Self::Element(id) => Some(*id),
            Self::Inline(_) | Self::Marked { .. } | Self::Object { .. } => None,
        }
    }
}

#[derive(Debug)]
pub struct Element<'document> {
    pub parent: Option<ObjectId>,
    pub page: Option<ObjectId>,
    pub properties: &'document Dictionary,
    pub children: Vec<Child<'document>>,
}

#[derive(derive_more::Debug)]
pub struct Tree<'document> {
    document: &'document Document,
    #[debug(skip)]
    structure: &'document lopdf::Document,
    root: ObjectId,
    inline_root: bool,
    properties: &'document Dictionary,
    roots: Vec<Child<'document>>,
    elements: HashMap<ObjectId, Element<'document>>,
}

impl<'document> Tree<'document> {
    #[must_use]
    pub fn roots(&self) -> &[Child<'document>] { &self.roots }

    #[must_use]
    pub fn get(&self, id: ObjectId) -> Option<&Element<'document>> { self.elements.get(&id) }

    pub fn reading_order(&self) -> impl Iterator<Item = (Option<ObjectId>, &Child<'document>)> {
        let mut stack = vec![(None, self.roots.iter())];
        iter::from_fn(move || {
            let (depth, parent, child) = stack.iter_mut().enumerate().rev().find_map(|(depth, (parent, children))| Some((depth, *parent, children.next()?)))?;
            stack.truncate(depth + 1);
            stack.extend(child.element().and_then(|id| self.get(id).map(|node| (Some(id), node.children.iter()))));
            Some((parent, child))
        })
    }

    pub fn revise(&self, changes: impl IntoIterator<Item = Change>) -> Result<Document, RemediationError> {
        let mut draft = Draft { tree: self, objects: BTreeMap::new(), children: HashMap::new(), parents: HashMap::new(), number_slots: OnceCell::new() };
        changes.into_iter().try_for_each(|change| draft.apply(change))?;
        draft.children.into_iter().try_for_each(|(id, mut children)| {
            (self.children(id)? != children)
                .then(|| {
                    let value = match children.len() {
                        0 | 1 => children.pop(),
                        _ => Some(Object::Array(children)),
                    };
                    place(stage(self, &mut draft.objects, id)?.as_dict_mut()?, K, value);
                    Ok::<_, lopdf::Error>(())
                })
                .transpose()?;
            Ok::<_, RemediationError>(())
        })?;
        Ok(self.document.revised(draft.objects)?)
    }

    fn children(&self, id: ObjectId) -> Result<&[Object], RemediationError> {
        let properties = (id == self.root).then_some(self.properties).or_else(|| self.get(id).map(|element| element.properties));
        Ok(child_objects(self.structure, properties.ok_or(RemediationError::Element(id))?)?)
    }
}

// --- [REMEDIATION]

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
    #[error("structure element {element:?} occurs under both {first:?} and {second:?}")]
    Repeated { element: ObjectId, first: Option<ObjectId>, second: Option<ObjectId> },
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

struct ParentSlots {
    slots: HashMap<i64, Slot>,
    shared: HashSet<ObjectId>,
}

struct Draft<'tree, 'document> {
    tree: &'tree Tree<'document>,
    objects: BTreeMap<ObjectId, Object>,
    children: HashMap<ObjectId, Vec<Object>>,
    parents: HashMap<ObjectId, ObjectId>,
    number_slots: OnceCell<ParentSlots>,
}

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
                    permitted(tree, &key, &object, value)?
                        .then(|| place(properties, &key, (!remove).then_some(object)))
                        .ok_or_else(|| RemediationError::Property { element, key: String::from_utf8_lossy(&key).into_owned() })
                })
            }
            Change::Order { parent, positions } => {
                let children = self.children(parent.unwrap_or(self.tree.root))?;
                (positions.len() == children.len()).ok_or(RemediationError::Order(parent))?;
                let mut entries = children.drain(..).map(Some).collect_vec();
                *children = positions.into_iter().map(|index| entries.get_mut(index)?.take()).collect::<Option<_>>().ok_or(RemediationError::Order(parent))?;
                Ok(())
            }
            Change::Move { element, parent, slot } => self.reparent(element, parent, slot),
            Change::Transfer { from, to } => self.transfer(from, to),
        }
    }

    fn parent(&self, id: ObjectId) -> Option<ObjectId> { self.parents.get(&id).copied().or_else(|| self.tree.get(id).map(|element| element.parent.unwrap_or(self.tree.root))) }

    fn children(&mut self, id: ObjectId) -> Result<&mut Vec<Object>, RemediationError> { self.children.entry(id).or_try_insert_with(|| self.tree.children(id).map(<[Object]>::to_vec)) }

    fn insert(&mut self, parent: ObjectId, slot: usize, value: Object) -> Result<(), RemediationError> {
        let children = self.children(parent)?;
        (slot <= children.len()).then(|| children.insert(slot, value)).ok_or(RemediationError::Order(Some(parent)))
    }

    fn reparent(&mut self, element: ObjectId, parent: ObjectId, slot: usize) -> Result<(), RemediationError> {
        let tree = self.tree;
        let source = self.parent(element).ok_or(RemediationError::Element(element))?;
        let target = tree.get(parent).ok_or(RemediationError::Element(parent))?;
        (!iter::successors(Some(parent), |&ancestor| self.parent(ancestor)).any(|ancestor| ancestor == element)).ok_or(RemediationError::Cycle { element, parent })?;
        let children = self.children(source)?;
        let position = children.iter().map(|object| tree.structure.dereference(object)).process_results(|mut entries| entries.position(|(id, _)| id == Some(element)))?;
        let child = position.and_then(|index| children.try_remove(index)).ok_or(RemediationError::Element(element))?;
        (source != parent)
            .then(|| {
                let properties = stage(tree, &mut self.objects, element)?.as_dict_mut()?;
                properties.set(P, parent);
                tree.get(element).and_then(|node| node.page).filter(|&page| Some(page) != target.page).into_iter().for_each(|page| properties.set(PG, page));
                Ok::<_, lopdf::Error>(self.parents.insert(element, parent))
            })
            .transpose()?;
        self.insert(parent, slot, child)
    }

    fn transfer(&mut self, (source, index): (ObjectId, usize), (destination, slot): (ObjectId, usize)) -> Result<(), RemediationError> {
        let tree = self.tree;
        let structure = tree.structure;
        let from = tree.get(source).ok_or(RemediationError::Element(source))?;
        let to = tree.get(destination).ok_or(RemediationError::Element(destination))?;
        let value = self.children(source)?.try_remove(index).ok_or(RemediationError::Content { element: source, index })?;
        let (page, owner, mcid) = match child(structure, from.page, &value)? {
            Child::Marked { page: Some(page), stream, mcid, .. } => Ok((page, stream.unwrap_or(page), Some(usize::try_from(mcid).map_err(lopdf::Error::from)?))),
            Child::Object { page: Some(page), object } => Ok((page, object, None)),
            Child::Element(_) | Child::Inline(_) | Child::Marked { .. } | Child::Object { .. } => Err(RemediationError::Content { element: source, index }),
        }?;
        (source != destination)
            .then(|| {
                let key = dictionary(structure.get_object(owner)?)?.get_deref(mcid.map_or(STRUCT_PARENT, |_| STRUCT_PARENTS), structure)?.as_i64()?;
                self.set_owner(key, mcid, source, destination)
            })
            .transpose()?;
        let relocate = Some(page) != to.page;
        let anchored = match resolved(structure, &value)? {
            Object::Integer(mark) if relocate => Object::Dictionary(dictionary! { TYPE => "MCR", PG => page, MCID => *mark }),
            Object::Dictionary(properties) if relocate && reference(properties, PG)?.is_none() => {
                let mut remapped = properties.clone();
                remapped.set(PG, page);
                Object::Dictionary(remapped)
            }
            _ => value,
        };
        self.insert(destination, slot, anchored)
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
            (structure.dereference(owner)?.0 == Some(source)).then(|| *owner = Object::Reference(destination)).ok_or(RemediationError::Owner { element: source, key })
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

pub fn tree(document: &Document) -> Result<Option<Tree<'_>>, RemediationError> {
    let structure = document.structure()?;
    let (catalog_id, value) = structure.dereference(structure.trailer.get(ROOT)?)?;
    let catalog = value.as_dict()?;
    let target = catalog.as_hashmap().get(STRUCT_TREE_ROOT).map(|object| structure.dereference(object)).transpose()?;
    target
        .filter(|(_, object)| !object.is_null())
        .map(|(id, object)| {
            let properties = object.as_dict()?;
            let roots = children(structure, properties, None)?;
            let elements = index(structure, &roots)?;
            let root = id.or(catalog_id).ok_or(lopdf::Error::ObjectIdMismatch)?;
            Ok(Tree { document, structure, root, inline_root: id.is_none(), properties, roots, elements })
        })
        .transpose()
}

fn index<'document>(structure: &'document lopdf::Document, roots: &[Child<'_>]) -> Result<HashMap<ObjectId, Element<'document>>, RemediationError> {
    let mut pending = roots.iter().rev().filter_map(Child::element).map(|id| (id, None, None)).collect_vec();
    let mut elements = HashMap::new();
    iter::from_fn(|| {
        pending.pop().map(|(element, parent, inherited)| {
            let properties = structure.get_dictionary(element)?;
            let page = reference(properties, PG)?.or(inherited);
            let children = children(structure, properties, page)?;
            pending.extend(children.iter().rev().filter_map(Child::element).map(|id| (id, Some(element), page)));
            let previous = elements.insert(element, Element { parent, page, properties, children });
            previous.map_or(Ok(()), |node| Err(RemediationError::Repeated { element, first: node.parent, second: parent }))
        })
    })
    .collect::<Result<(), _>>()?;
    Ok(elements)
}

pub(crate) fn child_objects<'held>(structure: &'held lopdf::Document, properties: &'held Dictionary) -> Result<&'held [Object], lopdf::Error> {
    let value = properties.as_hashmap().get(K).unwrap_or(&Object::Null);
    Ok(match resolved(structure, value)? {
        Object::Array(items) => items,
        Object::Null => &[],
        _ => core::slice::from_ref(value),
    })
}

fn children<'held>(structure: &'held lopdf::Document, properties: &'held Dictionary, page: Option<ObjectId>) -> Result<Vec<Child<'held>>, lopdf::Error> {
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
                Some(b"MCR") =>
                    Ok(Child::Marked { page: on()?, stream: reference(child, b"Stm")?, stream_owner: reference(child, b"StmOwn")?, mcid: u32::try_from(child.get_deref(MCID, structure)?.as_i64()?)? }),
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

fn reference(properties: &Dictionary, key: &[u8]) -> Result<Option<ObjectId>, lopdf::Error> { properties.as_hashmap().get(key).filter(|value| !value.is_null()).map(Object::as_reference).transpose() }

// --- [REVISION]

fn stage<'draft>(tree: &Tree<'_>, objects: &'draft mut BTreeMap<ObjectId, Object>, id: ObjectId) -> Result<&'draft mut Object, lopdf::Error> {
    let object = objects.entry(id).or_try_insert_with(|| tree.structure.get_object(id).cloned())?;
    match object {
        Object::Dictionary(catalog) if tree.inline_root && id == tree.root => catalog.get_mut(STRUCT_TREE_ROOT),
        value => Ok(value),
    }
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
            entry(tree.structure, tree.properties, b"Namespaces")?
                .map(Object::as_array)
                .transpose()?
                .into_iter()
                .flatten()
                .map(Object::as_reference)
                .process_results(|mut ids| ids.any(|item| item == id))?
        }
        (b"Ref", Object::Array(values)) => values.iter().map(Object::as_reference).process_results(|mut ids| ids.all(|id| tree.get(id).is_some()))?,
        _ => false,
    })
}

fn number_slots(structure: &lopdf::Document, root: &Object) -> Result<ParentSlots, lopdf::Error> {
    let mut slots = HashMap::new();
    let mut seen = HashSet::new();
    let mut shared = HashSet::new();
    leaves(structure, Some(root), Kind::Numbers).try_for_each(|entry| {
        let entry = entry?;
        slots.insert(entry.key.as_i64()?, entry.slot);
        let (id, value) = structure.dereference(entry.value)?;
        shared.extend(id.filter(|&id| matches!(value, Object::Array(_)) && !seen.insert(id)));
        Ok::<_, lopdf::Error>(())
    })?;
    Ok(ParentSlots { slots, shared })
}
