use core::iter;
use core::ops::RangeInclusive;
use std::collections::{BTreeMap, HashSet};

use hayro_syntax::object::dict::keys::{
    ACRO_FORM, AF, ANNOTS, COLLECTION, CROP_BOX, DESTS, ENCRYPT, EXTENSIONS, LANG, MARK_INFO, MEDIA_BOX, NAMES, OCPROPERTIES, OUTLINES, PAGE, PAGE_LABELS, PAGES, PARENT, PREV, RESOURCES, ROOT,
    ROTATE, STRUCT_PARENTS, STRUCT_TREE_ROOT, TYPE, VERSION, XREF_STM,
};
use itertools::Itertools as _;
use lopdf::{Dictionary, Object, ObjectId};

use super::Source;
use crate::PdfError;
use crate::objects::graph::{Relocation, reachable};
use crate::objects::{PDF_2_0, entry, inherited};
use crate::prepress::parts::{DPART, DPART_ROOT, Parts};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Placement {
    pub(super) trailer: Dictionary,
    pub(super) pages: Vec<ObjectId>,
    pub(super) originals: Vec<ObjectId>,
    pub(super) groups: Vec<(ObjectId, ObjectId)>,
    pub(super) objects: RangeInclusive<ObjectId>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn append(source: &Source<'_>, merged: &mut lopdf::Document, chosen: &[(usize, ObjectId)], plans: &mut [Parts]) -> Result<Placement, PdfError> {
    const INHERITED: [&[u8]; 4] = [RESOURCES, MEDIA_BOX, CROP_BOX, ROTATE];

    let structure = source.structure;
    let selected = chosen
        .iter()
        .map(|&(_, page)| page)
        .unique()
        .map(|page| {
            let inherited = inherited(structure, page, INHERITED)?;
            let sheet = structure.get_dictionary(page)?;
            let own = sheet.iter().filter(|(key, _)| !matches!(key.as_slice(), PARENT | DPART) && !INHERITED.contains(&key.as_slice())).map(|(key, value)| (key.as_slice(), value));
            let inherited = iter::zip(INHERITED, inherited).filter_map(|(key, value)| Some((key, value?)));
            Ok::<_, lopdf::Error>((page, own.chain(inherited).collect::<Vec<_>>()))
        })
        .collect::<Result<BTreeMap<_, _>, _>>()?;

    let primary = merged.objects.is_empty();
    let root = structure.trailer.get(ROOT)?.as_reference()?;
    let catalog = structure.get_dictionary(root)?;
    let catalog = catalog.iter().filter(|(key, _)| match key.as_slice() {
        DPART_ROOT | PAGE_LABELS | OCPROPERTIES | PAGES | VERSION => false,
        AF | COLLECTION | DESTS | EXTENSIONS | LANG | MARK_INFO | NAMES | OUTLINES | ACRO_FORM | STRUCT_TREE_ROOT => true,
        _ => primary,
    });
    let trailer = structure.trailer.iter().filter(|(key, _)| match key.as_slice() {
        PREV | XREF_STM | ENCRYPT => false,
        ROOT => true,
        _ => primary,
    });

    let properties = plans.iter_mut().flat_map(Parts::values).collect::<Vec<_>>();
    let roots = iter::chain(trailer.clone(), catalog.clone()).map(|(_, value)| value).chain(selected.values().flatten().map(|(_, value)| *value)).chain(properties.iter().map(|value| &**value));
    let mut admitted = reachable(structure, roots, |id, object| match object {
        Some(_) if id == root || source.sheets.contains(&id) => Ok(false),
        Some(Object::Dictionary(dictionary)) => Ok(!matches!(entry(structure, dictionary, TYPE)?, Some(Object::Name(kind)) if kind == PAGE || kind == PAGES)),
        Some(_) => Ok(true),
        None => Ok(false),
    })?;
    admitted.extend(selected.keys().copied().chain([root]));
    let offset = merged.max_id;
    let moved = Relocation::reserve(merged, admitted)?;
    properties.into_iter().for_each(|value| moved.rewrite(value));
    let clone_entry = |(key, value): (&Vec<u8>, &Object)| (key.clone(), value.clone());
    merged.objects.extend(moved.ids().filter(|&(id, _)| id != root).map(|(id, destination)| {
        let object = match selected.get(&id) {
            Some(fields) => Object::Dictionary(moved.dictionary(fields.iter().map(|&(key, value)| (key.to_vec(), value.clone())))),
            None => moved.remap(structure.objects[&id].clone()),
        };
        (destination, object)
    }));
    merged.set_object(moved.target(root).ok_or(lopdf::Error::ObjectNotFound(root))?, moved.dictionary(catalog.map(clone_entry)));

    let mut seen = HashSet::new();
    let mut originals = Vec::new();
    let pages = chosen
        .iter()
        .map(|&(_, page)| {
            let id = moved.target(page).ok_or(lopdf::Error::ObjectNotFound(page))?;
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
    let objects = (offset + 1, 0)..=(merged.max_id, u16::MAX);
    (merged.version.as_str() >= PDF_2_0 && source.version < PDF_2_0).then(|| crate::measurement::promote(merged, objects.clone())).transpose()?;
    Ok(Placement {
        trailer: moved.dictionary(trailer.map(clone_entry)),
        pages,
        originals,
        groups: source.groups.iter().filter_map(|&id| moved.target(id).map(|destination| (id, destination))).collect(),
        objects,
    })
}
