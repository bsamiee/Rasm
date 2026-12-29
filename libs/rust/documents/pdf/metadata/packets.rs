use std::borrow::Cow;
use std::collections::BTreeMap;

use hayro_syntax::object::dict::keys::{DL, F, F_DECODE_PARMS, F_FILTER, METADATA, ROOT, SUBTYPE, TYPE, VERSION};
use lopdf::{Dictionary, Object, ObjectId, Stream};

use super::Xmp;
use crate::objects::{dictionary, dictionary_mut, entry, place, streams};
use crate::prepress::parts;
use crate::{Document, PdfError, Refusal, Scope};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCOPED_PACKETS]

pub fn packet_bytes(document: &Document, scope: Scope) -> Result<Option<Cow<'_, [u8]>>, PdfError> {
    let structure = document.structure()?;
    Ok(content(structure, dictionary(structure.get_object(scope.resolve(document)?)?)?)?)
}

pub fn edit_packet<T>(document: &Document, scope: Scope, edit: impl FnOnce(&mut Option<Xmp>) -> Result<T, PdfError>) -> Result<(Document, T), PdfError> {
    let id = scope.resolve(document)?;
    let structure = document.structure()?;
    let previous = content(structure, dictionary(structure.get_object(id)?)?)?.as_deref().map(Xmp::parse).transpose()?;
    let mut packet = previous.clone();
    let result = edit(&mut packet)?;
    let revised = Xmp::apply(previous.as_ref(), packet.as_ref(), |bytes| document.revise(|prior, delta| install(prior, delta, scope, id, bytes)).map(|(updated, ())| updated))?;
    Ok((revised.unwrap_or_else(|| document.clone()), result))
}

pub fn replace_packets<'data>(document: &Document, packets: impl IntoIterator<Item = (Scope, Option<&'data [u8]>)>) -> Result<Document, PdfError> {
    let changes = packets.into_iter().map(|(scope, bytes)| scope.resolve(document).map(|id| (id, (scope, bytes)))).collect::<Result<BTreeMap<_, _>, _>>()?;
    document
        .revise(|prior, delta| {
            changes.into_iter().try_for_each(|(id, (scope, bytes))| {
                let baseline = content(prior, dictionary(prior.get_object(id)?)?)?;
                (bytes != baseline.as_deref())
                    .then(|| {
                        bytes.map(Xmp::parse).transpose()?;
                        install(prior, delta, scope, id, bytes.map(<[u8]>::to_vec))
                    })
                    .transpose()?;
                Ok(())
            })
        })
        .map(|(document, ())| document)
}

fn install(prior: &lopdf::Document, delta: &mut lopdf::Document, scope: Scope, id: ObjectId, bytes: Option<Vec<u8>>) -> Result<(), PdfError> {
    let original = prior.get_object(id)?;
    bytes
        .is_some()
        .then(|| {
            let kind = entry(prior, dictionary(original)?, TYPE)?.map(Object::as_name).transpose()?;
            let part = kind == Some(parts::DPART) || (matches!(scope, Scope::Object(_)) && matches!(original, Object::Dictionary(_)) && parts::contains(prior, id)?);
            (!part).ok_or_else(|| Refusal::MetadataProperty.named("DPart uses the DPM dictionary"))
        })
        .transpose()?;
    let mut owner = delta.objects.remove(&id).unwrap_or_else(|| original.clone());
    let installed = stage(prior, delta, dictionary_mut(&mut owner)?, bytes)?;
    delta.set_object(id, owner);
    installed.then(|| promote(prior, delta)).transpose()?;
    Ok(())
}

pub(super) fn stage(prior: &lopdf::Document, delta: &mut lopdf::Document, owner: &mut Dictionary, bytes: Option<Vec<u8>>) -> Result<bool, PdfError> {
    let metadata = bytes.map(|bytes| delta.try_add_object(metadata_stream(stream(prior, owner)?, bytes)).map(Object::Reference)).transpose()?;
    let installed = metadata.is_some();
    place(owner, METADATA, metadata);
    Ok(installed)
}

// --- [DOCUMENT_CATALOG]

pub(crate) fn packet(structure: &lopdf::Document) -> Result<Option<Xmp>, PdfError> { content(structure, structure.catalog()?)?.as_deref().map(Xmp::parse).transpose() }

pub(crate) fn replace_packet(structure: &mut lopdf::Document, packet: &Xmp) -> Result<(), PdfError> {
    let metadata = metadata_stream(stream(structure, structure.catalog()?)?, packet.serialize()?.into_bytes());
    let id = structure.try_add_object(metadata)?;
    structure.catalog_mut()?.set(METADATA, id);
    Ok(())
}

pub(super) fn promote(prior: &lopdf::Document, delta: &mut lopdf::Document) -> Result<(), PdfError> {
    const VERSION_WITH_METADATA: &str = "1.4";
    (delta.version.as_str() < VERSION_WITH_METADATA)
        .then(|| {
            let catalog = prior.dereference(prior.trailer.get(ROOT)?)?.0.ok_or(lopdf::Error::ObjectIdMismatch)?;
            let previous = prior.get_object(catalog)?;
            let target = delta.objects.entry(catalog).or_insert_with(|| previous.clone());
            dictionary_mut(target)?.set(VERSION, VERSION_WITH_METADATA);
            Ok::<_, PdfError>(())
        })
        .transpose()?;
    Ok(())
}

// --- [METADATA_STREAMS]

fn content<'held>(structure: &'held lopdf::Document, owner: &'held Dictionary) -> Result<Option<Cow<'held, [u8]>>, lopdf::Error> {
    stream(structure, owner)?.map(|stream| streams::content(structure, stream)).transpose()
}

fn stream<'held>(structure: &'held lopdf::Document, owner: &'held Dictionary) -> Result<Option<&'held Stream>, lopdf::Error> { entry(structure, owner, METADATA)?.map(Object::as_stream).transpose() }

fn metadata_stream(prior: Option<&Stream>, bytes: Vec<u8>) -> Stream {
    let mut dictionary = prior.map_or_else(Dictionary::new, |stream| stream.dict.clone());
    [F, F_FILTER, F_DECODE_PARMS, DL].into_iter().for_each(|key| drop(dictionary.remove(key)));
    dictionary.set(TYPE, Object::Name(METADATA.to_vec()));
    dictionary.set(SUBTYPE, "XML");
    let mut stream = Stream::new(dictionary, Vec::new());
    stream.set_plain_content(bytes);
    stream.with_compression(false)
}
