use core::iter;
use std::collections::{BTreeMap, HashSet};

use hayro_syntax::object::dict::keys::{KIDS, LIMITS, NAMES, NUMS};
use itertools::Either;
use lopdf::{Dictionary, Object, ObjectId, StringFormat};

use super::{entry, place, resolved};

// --- [TYPES] ----------------------------------------------------------------------------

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

impl Slot {
    pub(crate) fn replace(
        self,
        structure: &mut lopdf::Document,
        kind: Kind,
        root: impl FnOnce(&mut lopdf::Document) -> Result<&mut Dictionary, lopdf::Error>,
        value: Object,
    ) -> Result<(), lopdf::Error> {
        let list = match (self.leaf, self.list) {
            (_, Some(id)) => structure.get_object_mut(id)?.as_array_mut()?,
            (Some(id), None) => structure.get_dictionary_mut(id)?.get_mut(kind.key())?.as_array_mut()?,
            (None, None) => root(structure)?.get_mut(kind.key())?.as_array_mut()?,
        };
        list.get_mut(self.index).ok_or(lopdf::Error::InvalidOffset(self.index)).map(|entry| *entry = value)
    }
}

pub(crate) struct Leaf<'held> {
    pub(crate) key: &'held Object,
    pub(crate) value: &'held Object,
    pub(crate) slot: Slot,
}

// --- [OPERATIONS] -----------------------------------------------------------------------

pub(crate) fn leaves<'held>(
    structure: &'held lopdf::Document, root: Option<&'held Object>, kind: Kind,
) -> impl Iterator<Item = Result<Leaf<'held>, lopdf::Error>> {
    let mut pending = root.into_iter().map(|value| (true, value)).collect::<Vec<_>>();
    let mut seen = HashSet::new();
    iter::from_fn(move || {
        pending.pop().map(|(root, object)| {
            (!root).then(|| object.as_reference()).transpose()?;
            let (leaf, object) = structure.dereference(object)?;
            leaf.filter(|&id| !seen.insert(id)).map_or(Ok(()), |id| Err(lopdf::Error::ReferenceCycle(id)))?;
            let (list, pairs) = match (root, object) {
                (true, Object::Null) => (None, &[][..]),
                (_, object) => {
                    let node = object.as_dict()?;
                    let (list, values) = node.as_hashmap().get(kind.key()).map(|value| structure.dereference(value)).transpose()?.unwrap_or((None, &Object::Null));
                    let pairs = match values {
                        Object::Null => &[],
                        values => {
                            let (pairs, remainder) = values.as_array()?.as_chunks::<2>();
                            remainder.is_empty().then_some(pairs).ok_or(lopdf::Error::Parse(lopdf::ParseError::EndOfInput))?
                        }
                    };
                    let children = entry(structure, node, KIDS)?.map(Object::as_array).transpose()?;
                    pending.extend(children.into_iter().flatten().rev().map(|child| (false, child)));
                    (list, pairs)
                }
            };
            Ok::<_, lopdf::Error>((leaf, list, pairs))
        })
    }).flat_map(move |result| match result {
        Ok((leaf, list, pairs)) => Either::Left(pairs.iter().enumerate().map(move |(position, [key, value])| {
            resolved(structure, key).map(|key| Leaf { key, value, slot: Slot { leaf, list, index: 2 * position + 1 } })
        })),
        Err(error) => Either::Right(iter::once(Err(error))),
    })
}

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

pub(crate) fn unique<T: Clone>(name: &T, mut occupied: impl FnMut(&T) -> bool, numbered: impl Fn(&T, usize) -> T) -> Result<T, lopdf::Error> {
    iter::once(name.clone()).chain((2..=usize::MAX).map(|ordinal| numbered(name, ordinal))).find(|key| !occupied(key)).ok_or(lopdf::Error::ObjectIdOverflow)
}
