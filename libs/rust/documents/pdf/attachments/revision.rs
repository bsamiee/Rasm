use core::ptr;
use std::collections::{BTreeMap, HashMap};

use hayro_syntax::object::dict::keys::{CHECK_SUM, DESC, EF, F, MOD_DATE, PARAMS, SIZE, SUBTYPE, UF};
use itertools::Itertools as _;
use jiff::Timestamp;
use lopdf::{Dictionary, Object, Stream, decode_text_string, text_string};

use super::{Attachment, directory, read, remove_orphans};
use crate::objects::{nested, place, resolved};
use crate::objects::trees::Leaf;
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub struct Revision<'data> {
    pub filename: Option<&'data str> = None,
    pub description: Option<Option<&'data str>> = None,
    pub aliases: &'data [(&'data str, Option<&'data str>)] = &[],
    pub payload: Option<Replacement<'data>> = None,
}

#[derive(Clone, Debug)]
pub struct Replacement<'data> {
    pub bytes: Vec<u8>,
    pub variant: usize = 0,
    pub media_type: Option<&'data [u8]> = None,
    pub modified: Option<Timestamp> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn revise<'data>(document: &Document, mut change: impl FnMut(&Attachment<'_>) -> Option<Revision<'data>>) -> Result<Document, PdfError> {
    let mut revisions = read(document)?.into_iter().filter_map(|file| change(&file).map(|revision| (file, revision))).peekable();
    match revisions.peek() {
        None => Ok(document.clone()),
        Some(_) => document.rewrite(|structure| Ok(apply(document.structure()?, structure, revisions)?)).map(|(document, ())| document),
    }
}

fn apply<'document, 'data>(
    prior: &'document lopdf::Document,
    structure: &mut lopdf::Document,
    mut revisions: impl Iterator<Item = (Attachment<'document>, Revision<'data>)>,
) -> Result<(), lopdf::Error> {
    let previous = structure.traverse_objects(|_| {});
    let mut names = BTreeMap::new();
    let mut inline = HashMap::new();
    let aliases = directory(prior)?.map(|leaf| {
        let Leaf { key, value, .. } = leaf?;
        Ok::<_, lopdf::Error>((ptr::from_ref(resolved(prior, value)?), (decode_text_string(key)?, key.as_str()?)))
    }).process_results(|entries| entries.into_group_map())?;
    revisions.try_for_each(|(file, revision)| {
        let identity = ptr::from_ref(file.specification);
        let original = aliases.get(&identity).map(Vec::as_slice).unwrap_or_default();
        revision.aliases.iter().try_for_each(|(name, changed)| {
            let mut matching = original.iter().filter_map(|(alias, raw)| (alias == name).then_some(*raw));
            let unique = matching.next().filter(|_| matching.next().is_none()).ok_or_else(|| lopdf::Error::DictKey(format!("unique alias {name}")))?;
            names.insert(unique.to_vec(), changed.map(str::to_owned));
            Ok::<_, lopdf::Error>(())
        })?;
        let changed = revision.filename.is_some() || revision.description.is_some() || revision.payload.is_some();
        changed.then(|| {
            let mut specification = file.specification.as_dict()?.clone();
            revision.filename.map(text_string).into_iter().for_each(|filename| {
                specification.set(UF, filename.clone());
                specification.set(F, filename);
            });
            revision.description.into_iter().for_each(|description| place(&mut specification, DESC, description.map(text_string)));
            revision.payload.map(|replacement| replace(prior, structure, &mut specification, &file, replacement)).transpose()?;
            match file.id {
                Some(id) => structure.set_object(id, specification),
                None => { inline.insert(identity, Object::Dictionary(specification)); }
            }
            Ok::<_, lopdf::Error>(())
        }).transpose().map(|_| ())
    })?;
    (!inline.is_empty()).then(|| {
        structure.objects.iter_mut().filter_map(|(id, object)| prior.objects.get(id).map(|source| (source, object)))
            .for_each(|(source, object)| rewrite_inline(source, object, &inline));
    });
    super::names::change(structure, names)?;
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
