use core::ops::ControlFlow;
use core::{array, iter};
use std::collections::{BTreeMap, HashMap, HashSet};

use hayro_syntax::object::dict::keys::{ANNOTS, CROP_BOX, MEDIA_BOX, PAGES, PARENT, RESOURCES, ROTATE, STRUCT_PARENTS};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId, Stream};

use super::Source;
use crate::layers::Group;

// --- [MODELS] --------------------------------------------------------------------------

pub(super) struct Placement {
    pub(super) trailer: Dictionary,
    pub(super) pages: Vec<ObjectId>,
    pub(super) originals: Vec<ObjectId>,
    pub(super) groups: Vec<(ObjectId, Group)>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn append(source: &Source, merged: &mut lopdf::Document, chosen: &[(usize, ObjectId)]) -> Result<Placement, lopdf::Error> {
    const INHERITED: [&[u8]; 4] = [RESOURCES, MEDIA_BOX, CROP_BOX, ROTATE];
    #[stacksafe::stacksafe]
    fn shifted(object: &Object, relocated: &impl Fn(&ObjectId) -> Object) -> Object {
        let entries = |held: &Dictionary| held.iter().map(|(key, value)| (key.clone(), shifted(value, relocated))).collect::<Dictionary>();
        match object {
            Object::Reference(id) => relocated(id),
            Object::Array(items) => Object::Array(items.iter().map(|item| shifted(item, relocated)).collect()),
            Object::Dictionary(held) => Object::Dictionary(entries(held)),
            Object::Stream(stream) => Object::Stream(Stream { dict: entries(&stream.dict), content: stream.content.clone(), ..*stream }),
            Object::Null | Object::Boolean(_) | Object::Integer(_) | Object::Real(_) | Object::Name(_) | Object::String(..) => object.clone(),
        }
    }
    #[stacksafe::stacksafe]
    fn walked<F>(structure: &lopdf::Document, object: &Object, admits: &F, found: &mut HashSet<ObjectId>)
    where F: Fn(ObjectId, &Object) -> bool {
        match object {
            Object::Reference(id) => structure.objects.get(id).filter(|target| admits(*id, target) && found.insert(*id)).into_iter().for_each(|target| walked(structure, target, admits, found)),
            Object::Array(items) => items.iter().for_each(|item| walked(structure, item, admits, found)),
            Object::Dictionary(entries) | Object::Stream(Stream { dict: entries, .. }) => entries.iter().for_each(|(_, value)| walked(structure, value, admits, found)),
            Object::Null | Object::Boolean(_) | Object::Integer(_) | Object::Real(_) | Object::Name(_) | Object::String(..) => (),
        }
    }
    let structure = &source.structure;
    let inherited = |page: ObjectId| {
        let node = |id: ObjectId| match structure.objects.get(&id) {
            Some(Object::Dictionary(node)) => Some(node),
            Some(_) | None => None,
        };
        let parent = |held: &Dictionary| match held.as_hashmap().get(PARENT) {
            Some(Object::Reference(parent)) => Some(*parent),
            Some(_) | None => None,
        };
        let sheet = structure.get_dictionary(page)?;
        let own = INHERITED.map(|key| sheet.as_hashmap().get(key));
        let mut seen = HashSet::new();
        let start = own.iter().any(Option::is_none).then(|| parent(sheet)).flatten();
        let found = iter::successors(start, |&id| node(id).and_then(parent)).take_while(|&id| id != page && seen.insert(id)).filter_map(node).try_fold(own, |found, ancestor| {
            let found = array::from_fn(|index| found[index].or(ancestor.as_hashmap().get(INHERITED[index])));
            if found.iter().all(Option::is_some) { ControlFlow::Break(found) } else { ControlFlow::Continue(found) }
        });
        let (ControlFlow::Continue(found) | ControlFlow::Break(found)) = found;
        Ok::<_, lopdf::Error>(array::from_fn::<_, { INHERITED.len() }, _>(|index| own[index].is_none().then_some(found[index]).flatten()))
    };
    let selected = chosen.iter().map(|&(_, page)| page).unique().map(|page| inherited(page).map(|held| (page, held))).collect::<Result<BTreeMap<_, _>, _>>()?;
    let admits = |id: ObjectId, object: &Object| source.sheets.get(&id).map_or_else(|| !matches!(object, Object::Dictionary(node) if node.has_type(PAGES)), |page| selected.contains_key(page));
    let mut admitted = HashSet::new();
    selected.keys().for_each(|&page| walked(structure, &Object::Reference(page), &admits, &mut admitted));
    structure.trailer.iter().map(|(_, value)| value).chain(selected.values().flatten().flatten().copied()).for_each(|value| walked(structure, value, &admits, &mut admitted));
    let offset = merged.max_id;
    merged.max_id = offset.checked_add(u32::try_from(admitted.len())?).ok_or(lopdf::Error::ObjectIdOverflow)?;
    let moved = iter::zip(admitted.into_iter().sorted_unstable(), offset..merged.max_id).map(|(id, number)| (id, (number + 1, id.1))).collect::<HashMap<_, _>>();
    let relocated = |id: &ObjectId| moved.get(id).copied().map_or(Object::Null, Object::Reference);
    merged.objects.extend(moved.iter().map(|(id, &destination)| (destination, shifted(&structure.objects[id], &relocated))));
    selected.into_iter().try_for_each(|(page, held)| {
        let fields = iter::zip(INHERITED, held).filter_map(|(key, value)| value.map(|value| (key.to_vec(), shifted(value, &relocated))));
        merged.get_dictionary_mut(moved[&page]).map(|sheet| sheet.as_hashmap_mut().extend(fields))
    })?;
    let mut seen = HashSet::new();
    let mut originals = Vec::new();
    let pages = chosen
        .iter()
        .map(|&(_, page)| {
            let id = moved[&page];
            match seen.replace(id) {
                None => {
                    originals.push(id);
                    Ok(id)
                }
                Some(original) => {
                    let copy = merged
                        .get_dictionary(original)?
                        .iter()
                        .filter(|(key, _)| ![ANNOTS, STRUCT_PARENTS].contains(&key.as_slice()))
                        .map(|(key, value)| (key.clone(), value.clone()))
                        .collect::<Dictionary>();
                    merged.try_add_object(copy)
                }
            }
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(Placement {
        trailer: structure.trailer.iter().map(|(key, value)| (key.clone(), shifted(value, &relocated))).collect(),
        pages,
        originals,
        groups: source.groups.iter().filter_map(|(id, group)| moved.get(id).map(|&destination| (destination, group.clone()))).collect(),
    })
}
