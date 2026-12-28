use core::cell::{LazyCell, OnceCell};
use core::ptr;
use std::collections::{BTreeMap, HashMap, HashSet};

use hayro_syntax::object::dict::keys::{ANNOTS, CHECK_SUM, DESC, EF, F, FS, MOD_DATE, PARAMS, SIZE, SUBTYPE, UF};
use itertools::{Either, Itertools as _};
use jiff::Timestamp;
use lopdf::{Dictionary, Object, ObjectId, Stream, text_string};

use super::{Attachment, Location, array, association, directory_root_mut, names, read, remove_orphans, set_array};
use crate::objects::trees::Kind;
use crate::objects::{nested, page_id, place, resolved};
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub struct Revision<'data> {
    pub filename: Option<&'data str> = None,
    pub description: Option<Option<&'data str>> = None,
    pub aliases: &'data [(&'data str, Option<&'data str>)] = &[],
    pub bindings: Vec<(Location<'data>, Binding)> = Vec::new(),
    pub payload: Option<Replacement<'data>> = None,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Binding {
    Revised,
    Existing(ObjectId),
}

#[derive(Clone, Debug)]
pub struct Replacement<'data> {
    pub bytes: Vec<u8>,
    pub variant: usize = 0,
    pub media_type: Option<&'data [u8]> = None,
    pub modified: Option<Timestamp> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn revise<'document>(document: &'document Document, mut change: impl FnMut(&Attachment<'document>) -> Option<Revision<'document>>) -> Result<Document, PdfError> {
    let files = read(document)?;
    let mut revisions = files.iter().filter_map(|file| change(file).map(|revision| (file, revision))).peekable();
    match revisions.peek() {
        None => Ok(document.clone()),
        Some(_) => document.rewrite(|structure| apply(document, structure, &files, revisions)).map(|(document, ())| document),
    }
}

fn apply<'document: 'files, 'files>(
    document: &'document Document,
    structure: &mut lopdf::Document,
    files: &[Attachment<'document>],
    mut revisions: impl Iterator<Item = (&'files Attachment<'document>, Revision<'document>)>,
) -> Result<(), PdfError> {
    let prior = document.structure()?;
    let previous = structure.traverse_objects(|_| {});
    let index = OnceCell::new();
    let member = |name: &str, file: &Object| index.get_or_try_init(|| names::index(prior))?.member(name, Some(file));
    let retained = LazyCell::new(|| files.iter().filter_map(|file| file.id).collect::<HashSet<_>>());
    let mut renamed = BTreeMap::new();
    let mut bindings = Vec::new();
    let mut inline = HashMap::new();
    revisions.try_for_each(|(file, revision)| {
        let Revision { filename, description, aliases, bindings: selected, payload } = revision;
        aliases.iter().try_for_each(|(name, changed)| {
            let key = member(name, file.specification)?.key.as_str()?;
            renamed.insert(key.to_vec(), changed.map(str::to_owned));
            Ok::<_, lopdf::Error>(())
        })?;
        let mut available = file.locations.iter().collect::<HashSet<_>>();
        let (private, existing): (Vec<_>, Vec<_>) = selected.into_iter().map(|(location, target)| {
            available.remove(&location).ok_or(lopdf::Error::ObjectIdMismatch)?;
            match target {
                Binding::Revised => Ok(Either::Left(location)),
                Binding::Existing(id) => retained.contains(&id).then_some(Either::Right((file.specification, location, id))).ok_or(lopdf::Error::ObjectNotFound(id)),
            }
        }).process_results(|entries| entries.partition_map(core::convert::identity))?;
        bindings.extend(existing);
        let changed = !private.is_empty() || filename.is_some() || description.is_some() || payload.is_some();
        changed.then(|| {
            let mut specification = file.specification.as_dict()?.clone();
            filename.map(text_string).into_iter().for_each(|filename| {
                specification.set(UF, filename.clone());
                specification.set(F, filename);
            });
            description.into_iter().for_each(|description| place(&mut specification, DESC, description.map(text_string)));
            payload.map(|replacement| replace(prior, structure, &mut specification, file, replacement)).transpose()?;
            match (private.as_slice(), file.id) {
                ([], Some(id)) => structure.set_object(id, specification),
                ([], None) => { inline.insert(ptr::from_ref(file.specification), Object::Dictionary(specification)); }
                (_, _) => {
                    let id = structure.try_add_object(specification)?;
                    bindings.extend(private.into_iter().map(|location| (file.specification, location, id)));
                }
            }
            Ok::<_, lopdf::Error>(())
        }).transpose().map(|_| ())
    })?;
    (!inline.is_empty()).then(|| {
        structure.objects.iter_mut().filter_map(|(id, object)| prior.objects.get(id).map(|source| (source, object)))
            .for_each(|(source, object)| rewrite_inline(source, object, &inline));
    });
    let mut owners = BTreeMap::<_, HashMap<_, _>>::new();
    let mut markers = BTreeMap::<_, BTreeMap<_, _>>::new();
    bindings.into_iter().try_for_each(|(file, location, id)| {
        match location {
            Location::Name(name) => {
                let leaf = member(&name, file)?;
                renamed.get(leaf.key.as_str()?).is_none_or(Option::is_some).ok_or(lopdf::Error::DictKey(name))?;
                leaf.slot.edit(structure, Kind::Names, directory_root_mut, |entry| Ok(*entry = Object::Reference(id)))?;
            }
            Location::Associated { object, path, property } => {
                owners.entry((object, path, property)).or_default().insert(ptr::from_ref(file), id);
            }
            Location::Annotation { page, index } => { markers.entry(page).or_default().insert(index, id); }
        }
        Ok::<_, lopdf::Error>(())
    })?;
    association::edit(prior, structure, owners, |targets, file, entry| {
        Some(targets.get(&ptr::from_ref(file)).copied().map_or_else(|| entry.clone(), Object::Reference))
    })?;
    markers.into_iter().try_for_each(|(page, edits)| {
        let page = page_id(document.page(page)?)?;
        let mut entries = array(structure, structure.get_dictionary(page)?, ANNOTS)?.to_vec();
        edits.into_iter().try_for_each(|(index, id)| {
            let entry = entries.get_mut(index).ok_or(lopdf::Error::InvalidOffset(index))?;
            match entry {
                Object::Reference(annotation) => structure.get_dictionary_mut(*annotation)?,
                _ => entry.as_dict_mut()?,
            }.set(FS, id);
            Ok::<_, lopdf::Error>(())
        })?;
        Ok::<_, PdfError>(set_array(structure, page, ANNOTS, entries)?)
    })?;
    names::change(structure, renamed)?;
    remove_orphans(structure, previous);
    Ok(())
}

fn replace(
    prior: &lopdf::Document, structure: &mut lopdf::Document, specification: &mut Dictionary, files: &Attachment<'_>, replacement: Replacement<'_>,
) -> Result<(), lopdf::Error> {
    let original = files.files.get(replacement.variant).ok_or(lopdf::Error::InvalidOffset(replacement.variant))?.stream;
    let size = i64::try_from(replacement.bytes.len())?;
    let mut stream = original.clone();
    let mut params = nested(prior, &stream.dict, &[PARAMS])?.cloned().unwrap_or_default();
    params.remove(CHECK_SUM);
    params.set(SIZE, size);
    replacement.modified.into_iter().for_each(|modified| params.set(MOD_DATE, super::date(modified)));
    place(&mut stream.dict, PARAMS, Some(Object::Dictionary(params)));
    replacement.media_type.into_iter().for_each(|kind| stream.dict.set(SUBTYPE, Object::Name(kind.to_vec())));
    stream.set_plain_content(replacement.bytes);
    stream.compress()?;
    let id = structure.try_add_object(stream)?;
    let mut variants = nested(prior, specification, &[EF])?.cloned().ok_or_else(|| lopdf::Error::DictKey("EF".to_owned()))?;
    variants.iter_mut().try_for_each(|(_, item)| {
        let matches = resolved(prior, item)?.as_stream().is_ok_and(|stream| ptr::eq(stream, original));
        matches.then(|| *item = Object::Reference(id));
        Ok::<_, lopdf::Error>(())
    })?;
    specification.set(EF, variants);
    Ok(())
}

#[stacksafe::stacksafe]
fn rewrite_inline(prior: &Object, structure: &mut Object, edits: &HashMap<*const Object, Object>) {
    match (edits.get(&ptr::from_ref(prior)), prior, structure) {
        (Some(edit), _, held) => *held = edit.clone(),
        (None, Object::Array(before), Object::Array(after)) => before.iter().zip(after).for_each(|(before, after)| rewrite_inline(before, after, edits)),
        (None, Object::Dictionary(before), Object::Dictionary(after)) | (None, Object::Stream(Stream { dict: before, .. }), Object::Stream(Stream { dict: after, .. })) => {
            after.iter_mut().filter_map(|(key, value)| before.as_hashmap().get(key).map(|source| (source, value)))
                .for_each(|(source, value)| rewrite_inline(source, value, edits));
        }
        _ => (),
    }
}
