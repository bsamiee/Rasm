use core::cell::{LazyCell, OnceCell};
use core::{iter, mem, ptr};
use std::collections::{BTreeMap, HashMap, HashSet};

use hayro_syntax::object::dict::keys::{ANNOTS, CHECK_SUM, DESC, EF, F, FS, MOD_DATE, PARAMS, SIZE, SUBTYPE, UF};
use itertools::{Either, Itertools as _};
use jiff::Timestamp;
use lopdf::{Dictionary, Object, ObjectId, Stream, text_string};

use super::{Attachment, Location, array, association, names, read, remove_orphans, set_array};
use crate::objects::trees::Kind;
use crate::objects::{nested, page_id, resolved};
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Description<'data> {
    Set(&'data str),
    Remove,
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

#[derive(Clone, Debug)]
pub struct Revision<'data> {
    pub filename: Option<&'data str> = None,
    pub description: Option<Description<'data>> = None,
    pub aliases: &'data [(&'data str, Option<&'data str>)] = &[],
    pub bindings: Vec<(Location<'data>, Binding)> = Vec::new(),
    pub payload: Option<Replacement<'data>> = None,
}

impl Revision<'_> {
    fn specification(self, structure: &mut lopdf::Document, file: &Attachment<'_>) -> Result<Dictionary, lopdf::Error> {
        let mut specification = file.specification.as_dict()?.clone();
        self.filename.map(text_string).into_iter().for_each(|name| {
            specification.set(UF, name.clone());
            specification.set(F, name);
        });
        match self.description {
            Some(Description::Set(text)) => specification.set(DESC, text_string(text)),
            Some(Description::Remove) => {
                specification.remove(DESC);
            }
            None => (),
        }
        self.payload.map(|replacement| replace(structure, &mut specification, file, replacement)).transpose()?;
        Ok(specification)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILE_REVISIONS]

pub fn revise<'document>(document: &'document Document, mut change: impl FnMut(&Attachment<'document>) -> Option<Revision<'document>>) -> Result<Document, PdfError> {
    let files = read(document)?;
    let mut revisions = files.iter().filter_map(|file| change(file).map(|revision| (file, revision))).peekable();
    match revisions.peek() {
        None => Ok(document.clone()),
        Some(_) => document.rewrite(|structure| apply(document, structure, &files, revisions)).map(|(document, ())| document),
    }
}

fn apply<'document, 'files>(
    document: &'document Document,
    structure: &mut lopdf::Document,
    files: &[Attachment<'document>],
    mut revisions: impl Iterator<Item = (&'files Attachment<'document>, Revision<'document>)>,
) -> Result<(), PdfError>
where
    'document: 'files,
{
    let prior = document.structure()?;
    let previous = structure.traverse_objects(|_| {});
    let directory = OnceCell::new();
    let member = |name: &str, file: &Object| directory.get_or_try_init(|| names::index(prior))?.member(name, Some(file));
    let retained = LazyCell::new(|| files.iter().filter_map(|file| file.id).collect::<HashSet<_>>());
    let mut renamed = HashMap::new();
    let mut bindings = Vec::new();
    let mut inline = HashMap::new();

    revisions.try_for_each(|(file, mut revision)| {
        revision.aliases.iter().try_for_each(|&(name, changed)| {
            let key = member(name, file.specification)?.key.as_str()?;
            renamed.insert(key, changed);
            Ok::<_, lopdf::Error>(())
        })?;
        let mut available = file.locations.iter().collect::<HashSet<_>>();
        let (private, existing): (Vec<_>, Vec<_>) = mem::take(&mut revision.bindings)
            .into_iter()
            .map(|(location, target)| {
                available.remove(&location).ok_or(lopdf::Error::ObjectIdMismatch)?;
                match target {
                    Binding::Revised => Ok(Either::Left(location)),
                    Binding::Existing(id) => retained.contains(&id).then_some(Either::Right((file.specification, location, id))).ok_or(lopdf::Error::ObjectNotFound(id)),
                }
            })
            .process_results(|entries| entries.partition_map(core::convert::identity))?;
        bindings.extend(existing);
        let changed = !private.is_empty() || revision.filename.is_some() || revision.description.is_some() || revision.payload.is_some();
        let specification = changed.then(|| revision.specification(structure, file)).transpose()?;
        match (specification, &private, file.id) {
            (None, ..) => (),
            (Some(specification), [], Some(id)) => structure.set_object(id, specification),
            (Some(specification), [], None) => {
                inline.insert(ptr::from_ref(file.specification), Object::Dictionary(specification));
            }
            (Some(specification), ..) => {
                let id = structure.try_add_object(specification)?;
                bindings.extend(private.into_iter().map(|location| (file.specification, location, id)));
            }
        }
        Ok::<_, lopdf::Error>(())
    })?;

    (!inline.is_empty()).then(|| {
        structure.objects.iter_mut().filter_map(|(id, object)| prior.objects.get(id).map(|source| (source, object))).for_each(|(source, object)| rewrite_inline(source, object, &inline));
    });
    let mut owners = BTreeMap::<_, HashMap<_, _>>::new();
    let mut markers = BTreeMap::<_, BTreeMap<_, _>>::new();
    bindings.into_iter().try_for_each(|(file, location, id)| {
        match location {
            Location::Name(name) => {
                let leaf = member(&name, file)?;
                renamed.get(leaf.key.as_str()?).is_none_or(Option::is_some).ok_or(lopdf::Error::DictKey(name))?;
                leaf.slot.edit(structure, Kind::Names, names::directory_root_mut, |entry| {
                    *entry = Object::Reference(id);
                    Ok(())
                })?;
            }
            Location::Associated { object, path, property } => {
                owners.entry((object, path, property)).or_default().insert(ptr::from_ref(file), id);
            }
            Location::Annotation { page, index } => {
                markers.entry(page).or_default().insert(index, id);
            }
        }
        Ok::<_, lopdf::Error>(())
    })?;

    association::edit(prior, structure, owners, |targets, file, entry| Some(targets.get(&ptr::from_ref(file)).copied().map_or_else(|| entry.clone(), Object::Reference)))?;
    markers.into_iter().try_for_each(|(page, edits)| {
        let page = page_id(document.page(page)?)?;
        let mut entries = array(structure, structure.get_dictionary(page)?, ANNOTS)?.to_vec();
        edits.into_iter().try_for_each(|(index, id)| {
            let entry = entries.get_mut(index).ok_or(lopdf::Error::InvalidOffset(index))?;
            match entry {
                Object::Reference(annotation) => structure.get_dictionary_mut(*annotation)?,
                _ => entry.as_dict_mut()?,
            }
            .set(FS, id);
            Ok::<_, lopdf::Error>(())
        })?;
        Ok::<_, PdfError>(set_array(structure, page, ANNOTS, entries)?)
    })?;

    (!renamed.is_empty()).then(|| names::change(prior, structure, &previous, renamed)).transpose()?;
    remove_orphans(structure, previous);
    Ok(())
}

// --- [EMBEDDED_CONTENT]

fn replace(structure: &mut lopdf::Document, specification: &mut Dictionary, file: &Attachment<'_>, replacement: Replacement<'_>) -> Result<(), lopdf::Error> {
    let variant = file.files.get(replacement.variant).ok_or(lopdf::Error::InvalidOffset(replacement.variant))?;
    let prior = variant.structure;
    let original = variant.stream;
    let size = i64::try_from(replacement.bytes.len())?;
    let mut stream = Stream::new(original.dict.clone(), Vec::new()).with_compression(original.allows_compression);
    let mut params = nested(prior, &stream.dict, &[PARAMS])?.cloned().unwrap_or_default();
    params.remove(CHECK_SUM);
    params.set(SIZE, size);
    replacement.modified.into_iter().for_each(|modified| params.set(MOD_DATE, super::date(modified)));
    stream.dict.set(PARAMS, params);
    replacement.media_type.into_iter().for_each(|kind| stream.dict.set(SUBTYPE, Object::Name(kind.to_vec())));
    stream.set_plain_content(replacement.bytes);
    stream.compress()?;
    let id = structure.try_add_object(stream)?;
    let mut variants = nested(prior, specification, &[EF])?.cloned().ok_or_else(|| lopdf::Error::DictKey("EF".to_owned()))?;
    variants.iter_mut().try_for_each(|(_, item)| {
        let matches = matches!(resolved(prior, item)?, Object::Stream(candidate) if ptr::eq(candidate, original));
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
        (None, Object::Array(before), Object::Array(after)) => iter::zip(before, after).for_each(|(original, target)| rewrite_inline(original, target, edits)),
        (None, Object::Dictionary(before), Object::Dictionary(after)) | (None, Object::Stream(Stream { dict: before, .. }), Object::Stream(Stream { dict: after, .. })) => {
            after.iter_mut().filter_map(|(key, value)| before.as_hashmap().get(key).map(|source| (source, value))).for_each(|(source, value)| rewrite_inline(source, value, edits));
        }
        _ => (),
    }
}
