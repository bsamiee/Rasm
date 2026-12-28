use std::borrow::Cow;
use std::collections::BTreeMap;
use std::sync::Arc;

use hayro_syntax::PdfVersion;
use hayro_syntax::object::dict::keys::{METADATA, SUBTYPE, TYPE, VERSION};
use lopdf::{Dictionary, Object, Stream};

use crate::metadata::Xmp;
use crate::objects::{entry, place, stream_content};
use crate::{Document, PdfError, Refusal, Scope};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn packet_bytes(document: &Document, scope: Scope) -> Result<Option<Cow<'_, [u8]>>, PdfError> {
    let structure = document.structure()?;
    let owner = structure.get_object(scope.resolve(document)?)?;
    Ok(content(structure, dictionary_of(owner)?)?)
}

pub fn edit_packet<T>(document: &Document, scope: Scope, edit: impl FnOnce(&mut Option<Xmp>) -> Result<T, PdfError>) -> Result<(Document, T), PdfError> {
    let mut packet = packet_bytes(document, scope)?.as_deref().map(Xmp::parse).transpose()?;
    let previous = packet.as_ref().map(Xmp::serialize).transpose()?;
    let result = edit(&mut packet)?;
    let revised = packet.as_ref().map(Xmp::serialize).transpose()?;
    let document = match revised == previous {
        true => document.clone(),
        false => replace_packets(document, [(scope, revised.as_deref().map(str::as_bytes))])?,
    };
    Ok((document, result))
}

pub fn replace_packets<'data>(document: &Document, packets: impl IntoIterator<Item = (Scope, Option<&'data [u8]>)>) -> Result<Document, PdfError> {
    let catalog = Scope::Document.resolve(document)?;
    let changes = packets.into_iter().map(|(scope, bytes)| scope.resolve(document).map(|id| (id, (scope, bytes)))).collect::<Result<BTreeMap<_, _>, _>>()?;
    document.revise(|prior, delta| {
        let installs = changes.into_iter().try_fold(false, |installs, (id, (scope, bytes))| {
            let owner = prior.get_object(id)?;
            let dictionary = dictionary_of(owner)?;
            let unchanged = content(prior, dictionary).is_ok_and(|baseline| bytes == baseline.as_deref());
            match unchanged {
                true => Ok(installs),
                false => {
                    bytes.map(|bytes| {
                        let kind = entry(prior, dictionary, TYPE)?.and_then(|kind| kind.as_name().ok());
                        let can_install = match (scope, owner, kind) {
                            (_, _, Some(b"DPart")) => false,
                            (Scope::Object(_), Object::Dictionary(_), _) => !crate::prepress::parts::contains(prior, id)?,
                            _ => true,
                        };
                        can_install.then_some(()).ok_or_else(|| PdfError::Named { name: Arc::from("DPart uses the DPM dictionary"), refusal: Refusal::MetadataProperty })?;
                        Xmp::parse(bytes)
                    }).transpose()?;
                    let mut owner = owner.clone();
                    let dictionary = dictionary_of_mut(&mut owner)?;
                    stage(prior, delta, dictionary, bytes)?;
                    delta.set_object(id, owner);
                    Ok::<_, PdfError>(installs || bytes.is_some())
                }
            }
        })?;
        (installs && document.as_ref().version() < PdfVersion::Pdf14).then(|| {
            let mut owner = delta.objects.remove(&catalog).map_or_else(|| prior.get_object(catalog).cloned(), Ok)?;
            promote(document, dictionary_of_mut(&mut owner)?);
            delta.set_object(catalog, owner);
            Ok::<_, PdfError>(())
        }).transpose()?;
        Ok(())
    }).map(|(document, ())| document)
}

pub(crate) fn packet(structure: &lopdf::Document) -> Result<Option<Xmp>, PdfError> {
    content(structure, structure.catalog()?)?.as_deref().map(Xmp::parse).transpose()
}

pub(crate) fn replace_packet(structure: &mut lopdf::Document, packet: &Xmp) -> Result<(), PdfError> {
    let previous = stream(structure, structure.catalog()?)?;
    let metadata = metadata_stream(previous, packet.serialize()?.as_bytes());
    let id = structure.try_add_object(metadata)?;
    structure.catalog_mut()?.set(METADATA, id);
    Ok(())
}

pub(super) fn stage(prior: &lopdf::Document, delta: &mut lopdf::Document, owner: &mut Dictionary, bytes: Option<&[u8]>) -> Result<(), lopdf::Error> {
    let metadata = bytes.map(|bytes| {
        let previous = stream(prior, owner).ok().flatten();
        delta.try_add_object(metadata_stream(previous, bytes)).map(Object::Reference)
    }).transpose()?;
    place(owner, METADATA, metadata);
    Ok(())
}

pub(super) fn promote(document: &Document, catalog: &mut Dictionary) {
    (document.as_ref().version() < PdfVersion::Pdf14).then(|| catalog.set(VERSION, "1.4"));
}

fn content<'held>(structure: &'held lopdf::Document, owner: &'held Dictionary) -> Result<Option<Cow<'held, [u8]>>, lopdf::Error> {
    stream(structure, owner)?.map(stream_content).transpose()
}

fn stream<'held>(structure: &'held lopdf::Document, owner: &'held Dictionary) -> Result<Option<&'held Stream>, lopdf::Error> {
    entry(structure, owner, METADATA)?.map(Object::as_stream).transpose()
}

fn dictionary_of(owner: &Object) -> Result<&Dictionary, lopdf::Error> {
    match owner {
        Object::Stream(stream) => Ok(&stream.dict),
        _ => owner.as_dict(),
    }
}

fn dictionary_of_mut(owner: &mut Object) -> Result<&mut Dictionary, lopdf::Error> {
    match owner {
        Object::Stream(stream) => Ok(&mut stream.dict),
        _ => owner.as_dict_mut(),
    }
}

fn metadata_stream(prior: Option<&Stream>, bytes: &[u8]) -> Stream {
    let mut dictionary = prior.map_or_else(Dictionary::new, |stream| stream.dict.clone());
    dictionary.set(TYPE, "Metadata");
    dictionary.set(SUBTYPE, "XML");
    let mut stream = Stream::new(dictionary, Vec::new());
    stream.set_plain_content(bytes.to_vec());
    stream.with_compression(false)
}
