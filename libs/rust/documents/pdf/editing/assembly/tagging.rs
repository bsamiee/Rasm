use core::{iter, slice};
use std::collections::{BTreeMap, HashSet};

use hayro_syntax::object::dict::keys::{CLASS_MAP, K, NUMS, OBJR, P, PARENT_TREE, PARENT_TREE_NEXT_KEY, PG, RESOURCES, ROLE_MAP, STRUCT_PARENT, STRUCT_PARENTS, STRUCT_TREE_ROOT, TYPE};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, Stream, dictionary};

use super::placement::Placement;
use super::{Assembly, annotations};
use crate::objects::{entry, leaves, nested, references, resolved};

// --- [MODELS] --------------------------------------------------------------------------

struct Tagging {
    kids: Vec<Object>,
    numbers: Vec<(i64, Object)>,
    span: i64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn merge(assembly: &mut Assembly, catalogs: &[Dictionary], placements: &[Placement], structure_root: ObjectId) -> Result<Option<Dictionary>, lopdf::Error> {
    let mut kids = Vec::new();
    let mut numbers = BTreeMap::new();
    let mut roles = Dictionary::new();
    let mut classes = Dictionary::new();
    let merge_entries = |structure: &lopdf::Document, tree: &Dictionary, key: &[u8], target: &mut Dictionary| {
        nested(structure, tree, &[key])?.into_iter().flat_map(Dictionary::iter).for_each(|(name, value)| {
            target.as_hashmap_mut().entry(name.clone()).or_insert_with(|| value.clone());
        });
        Ok::<_, lopdf::Error>(())
    };
    let mut append = |target: &mut Assembly, tree: &Dictionary, placement: &Placement, base: i64| {
        let tagged = tagging(target, tree, &placement.originals, base, structure_root)?;
        let next_key = i64::try_from(i128::from(base) + i128::from(tagged.span))?;
        kids.extend(tagged.kids);
        numbers.extend(tagged.numbers);
        [(ROLE_MAP, &mut roles), (CLASS_MAP, &mut classes)].into_iter().try_for_each(|(key, entries)| merge_entries(&target.structure, tree, key, entries))?;
        Ok::<_, lopdf::Error>(Some(next_key))
    };
    let next_key = iter::zip(catalogs, placements).try_fold(None, |next_key, (catalog, placement)| match nested(&assembly.structure, catalog, &[STRUCT_TREE_ROOT])?.cloned() {
        Some(tree) => append(assembly, &tree, placement, next_key.unwrap_or_default()),
        None => Ok(next_key),
    })?;
    Ok(next_key.map(|next_key| {
        dictionary! {
            TYPE => Object::Name(STRUCT_TREE_ROOT.to_vec()),
            K => kids,
            PARENT_TREE => dictionary! { NUMS => numbers.into_iter().flat_map(|(key, value)| [Object::Integer(key), value]).collect::<Vec<_>>() },
            PARENT_TREE_NEXT_KEY => next_key,
            ROLE_MAP => roles,
            CLASS_MAP => classes,
        }
    }))
}

fn tagging(assembly: &mut Assembly, tree: &Dictionary, originals: &[ObjectId], base: i64, root: ObjectId) -> Result<Tagging, lopdf::Error> {
    fn children<'tree>(structure: &'tree lopdf::Document, node: &'tree Dictionary) -> Result<Option<&'tree [Object]>, lopdf::Error> {
        let raw = node.as_hashmap().get(K);
        Ok(match raw.map(|value| resolved(structure, value)).transpose()? {
            None | Some(Object::Null) => None,
            Some(Object::Array(items)) => Some(items.as_slice()),
            Some(Object::Dictionary(_)) => raw.map(slice::from_ref),
            Some(single) => Some(slice::from_ref(single)),
        })
    }

    #[stacksafe::stacksafe]
    fn marked(structure: &mut lopdf::Document, held: &HashSet<ObjectId>, root: ObjectId, page: Option<bool>, path: &mut HashSet<ObjectId>) -> Result<bool, lopdf::Error> {
        let placed = |holder: &Dictionary, inherited: Option<bool>| match holder.as_hashmap().get(PG) {
            Some(Object::Reference(sheet)) => Some(held.contains(sheet)),
            Some(_) => Some(false),
            None => inherited,
        };
        path.insert(root).ok_or(lopdf::Error::ReferenceCycle(root))?;
        let node = structure.get_dictionary(root)?;
        let here = placed(node, page);
        let kept = match children(structure, node)?.map(<[Object]>::to_vec) {
            None => Ok(here != Some(false)),
            Some(items) => {
                let kept = items
                    .into_iter()
                    .map(|item| {
                        let keep = match (&item, resolved(structure, &item)?) {
                            (Object::Integer(_), _) => here == Some(true),
                            (Object::Dictionary(reference), _) => placed(reference, here) == Some(true),
                            (Object::Reference(_), Object::Dictionary(reference)) if reference.has_type(b"MCR") || reference.has_type(OBJR) => placed(reference, here) == Some(true),
                            (Object::Reference(element), Object::Dictionary(_)) => marked(structure, held, *element, here, path)?,
                            _ => false,
                        };
                        Ok::<_, lopdf::Error>(keep.then_some(item))
                    })
                    .filter_map(Result::transpose)
                    .collect::<Result<Vec<_>, _>>()?;
                let keep = !kept.is_empty();
                structure.get_dictionary_mut(root)?.set(K, kept);
                Ok(keep)
            }
        };
        path.remove(&root);
        kept
    }
    let mut numbers = nested(&assembly.structure, tree, &[PARENT_TREE])?
        .map(|numbers| leaves(&assembly.structure, numbers, NUMS, &|key, value| key.as_i64().map(|key| (key, value.clone()))))
        .transpose()?
        .unwrap_or_default()
        .into_iter()
        .collect::<BTreeMap<_, _>>();
    let declared = entry(&assembly.structure, tree, PARENT_TREE_NEXT_KEY)?.map(Object::as_i64).transpose()?;
    let span = iter::chain(numbers.keys().next_back().map(|&key| i64::try_from(i128::from(key) + 1)).transpose()?, declared).max().unwrap_or_default();
    let annotated = originals.iter().map(|&page| annotations(assembly, page)).flatten_ok().collect::<Result<Vec<_>, _>>()?;
    let resources = originals.iter().map(|&page| nested(&assembly.structure, assembly.structure.get_dictionary(page)?, &[RESOURCES])).flatten_ok();
    let forms = super::super::forms(&assembly.structure, resources)?;
    let numbers = originals
        .iter()
        .map(|&id| (id, STRUCT_PARENTS))
        .chain(annotated.into_iter().unique().map(|id| (id, STRUCT_PARENT)))
        .chain(forms.into_iter().map(|id| (id, STRUCT_PARENTS)))
        .map(|(id, key)| match assembly.structure.get_object_mut(id)? {
            Object::Dictionary(holder) | Object::Stream(Stream { dict: holder, .. }) if let Some(own) = holder.as_hashmap().get(key).map(Object::as_i64).transpose()? => {
                let shifted = i64::try_from(i128::from(own) + i128::from(base))?;
                holder.set(key, shifted);
                Ok::<_, lopdf::Error>(numbers.remove(&own).map(|value| (shifted, value)))
            }
            _ => Ok(None),
        })
        .filter_map(Result::transpose)
        .collect::<Result<Vec<_>, _>>()?;
    let top_ids = children(&assembly.structure, tree)?.map_or_else(Vec::new, |children| references(children).collect());
    let mut path = HashSet::new();
    let kids = top_ids
        .into_iter()
        .map(|element| {
            marked(&mut assembly.structure, &assembly.held, element, None, &mut path)?
                .then(|| {
                    assembly.structure.get_dictionary_mut(element)?.set(P, root);
                    Ok::<_, lopdf::Error>(Object::Reference(element))
                })
                .transpose()
        })
        .filter_map(Result::transpose)
        .collect::<Result<Vec<_>, _>>()?;
    Ok(Tagging { kids, numbers, span })
}
