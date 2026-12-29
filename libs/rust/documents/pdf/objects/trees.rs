use core::hash::Hash;
use core::iter;
use std::collections::{BTreeMap, HashMap, HashSet};

use hayro_syntax::object::dict::keys::{KIDS, LIMITS, NAMES, NUMS};
use itertools::{Either, Itertools as _};
use lopdf::{Dictionary, Object, ObjectId, StringFormat};

use super::{listed, place, resolved};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
pub(crate) enum Kind {
    Names,
    Numbers,
}

impl Kind {
    const fn key(self) -> &'static [u8] {
        match self {
            Self::Names => NAMES,
            Self::Numbers => NUMS,
        }
    }
}

#[derive(Clone, Copy)]
pub(crate) struct Slot {
    pub(crate) leaf: Option<ObjectId>,
    pub(crate) list: Option<ObjectId>,
    pub(crate) index: usize,
}

pub(crate) struct Leaf<'held> {
    pub(crate) key: &'held Object,
    pub(crate) value: &'held Object,
    pub(crate) slot: Slot,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

pub(crate) fn leaves<'held>(structure: &'held lopdf::Document, root: Option<&'held Object>, kind: Kind) -> impl Iterator<Item = Result<Leaf<'held>, lopdf::Error>> {
    let mut pending = root.into_iter().map(|value| (true, value)).collect::<Vec<_>>();
    let mut seen = HashSet::new();
    let mut keys = HashSet::new();
    iter::from_fn(move || {
        pending.pop().map(|(top, object)| {
            (!top).then(|| object.as_reference()).transpose()?;
            let (leaf, object) = structure.dereference(object)?;
            leaf.filter(|&id| !seen.insert(id)).map_or(Ok(()), |id| Err(lopdf::Error::ReferenceCycle(id)))?;
            let node = (!(top && object.is_null())).then(|| object.as_dict()).transpose()?;
            let (list, pairs) = node.map(|node| pair_list(structure, node, kind)).transpose()?.unwrap_or_default();
            let children = node.map(|node| listed(structure, node, KIDS)).transpose()?.flatten();
            pending.extend(children.into_iter().flatten().rev().map(|child| (false, child)));
            Ok::<_, lopdf::Error>((leaf, list, pairs))
        })
    })
    .map_ok(|(leaf, list, pairs)| pairs.iter().enumerate().map(move |(position, pair)| (Slot { leaf, list, index: 2 * position + 1 }, pair)))
    .flatten_ok()
    .map(move |leaf| {
        let (slot, [key, value]) = leaf?;
        let key = resolved(structure, key)?;
        let identity = match kind {
            Kind::Names => Either::Left(key.as_str()?),
            Kind::Numbers => Either::Right(key.as_i64()?),
        };
        keys.insert(identity).then_some(Leaf { key, value, slot }).ok_or_else(|| lopdf::Error::Syntax("duplicate PDF tree key".to_owned()))
    })
}

fn pair_list<'document>(structure: &'document lopdf::Document, node: &'document Dictionary, kind: Kind) -> Result<(Option<ObjectId>, &'document [[Object; 2]]), lopdf::Error> {
    let (list, values) = node.as_hashmap().get(kind.key()).map(|value| structure.dereference(value)).transpose()?.unwrap_or((None, &Object::Null));
    match values {
        Object::Null => Ok((list, &[])),
        values => {
            let (pairs, remainder) = values.as_array()?.as_chunks::<2>();
            remainder.is_empty().then_some((list, pairs)).ok_or(lopdf::Error::Parse(lopdf::ParseError::EndOfInput))
        }
    }
}

// --- [ENCODING]

pub(crate) fn names(root: Dictionary, entries: BTreeMap<Vec<u8>, Object>) -> Option<Object> {
    let values = (!entries.is_empty()).then(|| Object::Array(entries.into_iter().flat_map(|(name, value)| [Object::String(name, StringFormat::Hexadecimal), value]).collect()));
    let root = written(root, Kind::Names, values);
    (!root.is_empty()).then_some(Object::Dictionary(root))
}

pub(crate) fn numbers(root: Dictionary, entries: impl IntoIterator<Item = (i64, Object)>) -> Dictionary {
    written(root, Kind::Numbers, Some(Object::Array(entries.into_iter().flat_map(|(number, value)| [Object::Integer(number), value]).collect())))
}

fn written(mut root: Dictionary, kind: Kind, values: Option<Object>) -> Dictionary {
    root.remove(KIDS);
    root.remove(LIMITS);
    place(&mut root, kind.key(), values);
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
