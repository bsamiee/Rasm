use std::collections::HashSet;

use hayro_syntax::object::dict::keys::{D, KIDS};
use lopdf::{Dictionary, Object, ObjectId};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn resolved<'held>(structure: &'held lopdf::Document, object: &'held Object) -> Result<&'held Object, lopdf::Error> {
    static NULL: Object = Object::Null;
    match structure.dereference(object) {
        Err(lopdf::Error::ObjectNotFound(_)) => Ok(&NULL),
        found => found.map(|(_, target)| target),
    }
}

pub(crate) fn entry<'held>(structure: &'held lopdf::Document, holder: &'held Dictionary, key: impl AsRef<[u8]>) -> Result<Option<&'held Object>, lopdf::Error> {
    Ok(holder.as_hashmap().get(key.as_ref()).map(|value| resolved(structure, value)).transpose()?.filter(|value| !value.is_null()))
}

pub(crate) fn nested<'held>(structure: &'held lopdf::Document, holder: &'held Dictionary, path: &[&[u8]]) -> Result<Option<&'held Dictionary>, lopdf::Error> {
    path.iter().try_fold(Some(holder), |found, key| found.map(|parent| entry(structure, parent, key)?.map(Object::as_dict).transpose()).transpose().map(Option::flatten))
}

pub(crate) fn place(dictionary: &mut Dictionary, key: &[u8], value: Option<Object>) {
    match value {
        Some(value) => dictionary.set(key, value),
        None => drop(dictionary.remove(key)),
    }
}

pub(crate) fn present<const N: usize>(fields: [(&[u8], Option<Object>); N]) -> impl Iterator<Item = (Vec<u8>, Object)> {
    fields.into_iter().filter_map(|(key, value)| value.map(|value| (key.to_vec(), value)))
}

pub(crate) fn references(items: &[Object]) -> impl Iterator<Item = ObjectId> {
    items.iter().filter_map(|object| match object {
        Object::Reference(id) => Some(*id),
        _ => None,
    })
}

pub(crate) fn explicit<'held>(structure: &'held lopdf::Document, value: &'held Object) -> Result<Option<&'held Vec<Object>>, lopdf::Error> {
    match resolved(structure, value)? {
        Object::Array(target) => Ok(Some(target)),
        Object::Dictionary(action) => entry(structure, action, D)?.map(Object::as_array).transpose(),
        _ => Ok(None),
    }
}

pub(crate) fn leaves<K, F>(structure: &lopdf::Document, root: &Dictionary, list: &[u8], key: &F) -> Result<Vec<(K, Object)>, lopdf::Error>
where F: Fn(&Object) -> Result<K, lopdf::Error> {
    #[stacksafe::stacksafe]
    fn walked<K, F>(structure: &lopdf::Document, node: &Dictionary, list: &[u8], key: &F, path: &mut HashSet<ObjectId>, leaves: &mut Vec<(K, Object)>) -> Result<(), lopdf::Error>
    where F: Fn(&Object) -> Result<K, lopdf::Error> {
        entry(structure, node, list)?
            .map(Object::as_array)
            .transpose()?
            .into_iter()
            .flat_map(|pairs| pairs.as_chunks::<2>().0)
            .try_for_each(|[name, value]| key(name).map(|name| leaves.push((name, value.clone()))))?;
        entry(structure, node, KIDS)?.map(Object::as_array).transpose()?.into_iter().flatten().try_for_each(|child| {
            let id = child.as_reference()?;
            path.insert(id).ok_or(lopdf::Error::ReferenceCycle(id))?;
            walked(structure, structure.get_dictionary(id)?, list, key, path, leaves)?;
            path.remove(&id);
            Ok(())
        })
    }
    let mut leaves = Vec::new();
    walked(structure, root, list, key, &mut HashSet::new(), &mut leaves).map(|()| leaves)
}
