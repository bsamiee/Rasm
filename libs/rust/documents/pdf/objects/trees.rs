use core::hash::Hash;
use core::{iter, mem};
use std::collections::{BTreeMap, HashMap, HashSet};

use hayro_syntax::object::dict::keys::{KIDS, LIMITS, NAMES, NUMS};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, StringFormat, text_string};

use super::{listed, place, resolved};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
pub(crate) enum Slot {
    Array(ObjectId, usize),
    Node(Option<ObjectId>, &'static [u8], usize),
}

impl Slot {
    pub(crate) fn entries<'draft, T>(
        self,
        draft: &'draft mut T,
        edit: impl FnOnce(&'draft mut T, Option<ObjectId>) -> Result<&'draft mut Object, lopdf::Error>,
    ) -> Result<(&'draft mut [Object], usize), lopdf::Error> {
        let (items, index) = match self {
            Self::Array(id, index) => (edit(draft, Some(id))?, index),
            Self::Node(id, key, index) => (edit(draft, id)?.as_dict_mut()?.get_mut(key)?, index),
        };
        Ok((items.as_array_mut()?, index))
    }
}

pub(crate) struct Leaf<'held, K = &'held [u8]> {
    pub(crate) key: K,
    pub(crate) encoded: &'held Object,
    pub(crate) value: &'held Object,
    pub(crate) slot: Slot,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

pub(crate) fn read_names<'held>(structure: &'held lopdf::Document, root: Option<&'held Object>) -> impl Iterator<Item = Result<Leaf<'held>, lopdf::Error>> {
    leaves(structure, root, NAMES, Object::as_str)
}

pub(crate) fn read_numbers<'held>(structure: &'held lopdf::Document, root: Option<&'held Object>) -> impl Iterator<Item = Result<Leaf<'held, i64>, lopdf::Error>> {
    leaves(structure, root, NUMS, Object::as_i64)
}

fn leaves<'held, K>(
    structure: &'held lopdf::Document,
    root: Option<&'held Object>,
    field: &'static [u8],
    decode: impl Fn(&'held Object) -> Result<K, lopdf::Error>,
) -> impl Iterator<Item = Result<Leaf<'held, K>, lopdf::Error>>
where
    K: Copy + Eq + Hash,
{
    let mut pending = root.into_iter().map(|value| (true, value)).collect::<Vec<_>>();
    let mut seen = HashSet::new();
    let mut keys = HashSet::new();
    iter::from_fn(move || {
        pending.pop().map(|(top, object)| {
            (!top).then(|| object.as_reference()).transpose()?;
            let (leaf, object) = structure.dereference(object)?;
            leaf.filter(|&id| !seen.insert(id)).map_or(Ok(()), |id| Err(lopdf::Error::ReferenceCycle(id)))?;
            let node = (!(top && object.is_null())).then(|| object.as_dict()).transpose()?;
            let (list, pairs) = node.map(|node| pair_list(structure, node, field)).transpose()?.unwrap_or_default();
            let children = node.map(|node| listed(structure, node, KIDS)).transpose()?.flatten();
            pending.extend(children.into_iter().flatten().rev().map(|child| (false, child)));
            Ok::<_, lopdf::Error>((leaf, list, pairs))
        })
    })
    .map_ok(move |(leaf, list, pairs)| {
        pairs.iter().enumerate().map(move |(position, pair)| {
            let index = 2 * position + 1;
            (list.map_or(Slot::Node(leaf, field, index), |id| Slot::Array(id, index)), pair)
        })
    })
    .flatten_ok()
    .map(move |leaf| {
        let (slot, [raw, value]) = leaf?;
        let encoded = resolved(structure, raw)?;
        let key = decode(encoded)?;
        keys.insert(key).then_some(Leaf { key, encoded, value, slot }).ok_or_else(|| lopdf::Error::Syntax("duplicate PDF tree key".to_owned()))
    })
}

fn pair_list<'document>(structure: &'document lopdf::Document, node: &'document Dictionary, field: &[u8]) -> Result<(Option<ObjectId>, &'document [[Object; 2]]), lopdf::Error> {
    let (list, values) = node.as_hashmap().get(field).map(|value| structure.dereference(value)).transpose()?.unwrap_or((None, &Object::Null));
    match values {
        Object::Null => Ok((list, &[])),
        values => {
            let (pairs, remainder) = values.as_array()?.as_chunks::<2>();
            remainder.is_empty().then_some((list, pairs)).ok_or(lopdf::Error::Parse(lopdf::ParseError::EndOfInput))
        }
    }
}

// --- [ENCODING]

pub(crate) fn text_key(text: &str) -> Result<Vec<u8>, lopdf::Error> { text_string(text).as_str_mut().map(mem::take) }

pub(crate) fn names(root: Dictionary, entries: BTreeMap<Vec<u8>, Object>) -> Option<Object> {
    let values = (!entries.is_empty()).then(|| Object::Array(entries.into_iter().flat_map(|(name, value)| [Object::String(name, StringFormat::Hexadecimal), value]).collect()));
    let root = written(root, NAMES, values);
    (!root.is_empty()).then_some(Object::Dictionary(root))
}

pub(crate) fn numbers(root: Dictionary, entries: impl IntoIterator<Item = (i64, Object)>) -> Dictionary {
    written(root, NUMS, Some(Object::Array(entries.into_iter().flat_map(|(number, value)| [Object::Integer(number), value]).collect())))
}

fn written(mut root: Dictionary, field: &[u8], values: Option<Object>) -> Dictionary {
    root.remove(KIDS);
    root.remove(LIMITS);
    place(&mut root, field, values);
    root
}

// --- [KEY_COLLISIONS]

pub(crate) fn aliases<T, V>(occupied: impl IntoIterator<Item = T>, offered: impl IntoIterator<Item = (T, V)>, numbered: impl Fn(&T, usize) -> T) -> impl Iterator<Item = Result<(T, V), lopdf::Error>>
where T: Clone + Eq + Hash {
    let mut taken = occupied.into_iter().collect::<HashSet<_>>();
    let entries = offered.into_iter().map(|(name, value)| (taken.insert(name.clone()), name, value)).collect::<Vec<_>>();
    let mut numbers = HashMap::new();
    entries.into_iter().map(move |(first, name, value)| {
        let alias = (!first)
            .then(|| {
                numbers.entry(name.clone()).or_insert(2..=usize::MAX).map(|ordinal| numbered(&name, ordinal)).find(|candidate| taken.insert(candidate.clone())).ok_or(lopdf::Error::ObjectIdOverflow)
            })
            .transpose()?;
        Ok((alias.unwrap_or(name), value))
    })
}

pub(crate) fn unique<T>(name: &T, mut occupied: impl FnMut(&T) -> bool, numbered: impl Fn(&T, usize) -> T) -> Result<T, lopdf::Error>
where T: Clone {
    iter::once(name.clone()).chain((2..=usize::MAX).map(|ordinal| numbered(name, ordinal))).find(|key| !occupied(key)).ok_or(lopdf::Error::ObjectIdOverflow)
}
