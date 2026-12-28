use hayro_syntax::object::dict::keys::{DISPLAY_DOC_TITLE, INFO, LANG, VIEWER_PREFERENCES};
use lopdf::{Dictionary, Object, decode_text_string, text_string};

use crate::objects::{entry, nested, place};
use crate::{Document, PdfError, Scope};

// --- [MODULES] -------------------------------------------------------------------------

mod packets;
mod pieces;
mod value;
mod xmp;

// --- [TYPES] -----------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Metadata {
    pub information: Option<Dictionary>,
    pub xmp: Option<Xmp>,
    pub language: Option<String>,
    pub display_title: Option<bool>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn read(document: &Document) -> Result<Metadata, PdfError> {
    let structure = document.structure()?;
    let catalog = structure.catalog()?;
    Ok(Metadata {
        information: nested(structure, &structure.trailer, &[INFO])?.cloned(),
        xmp: packet(structure)?,
        language: entry(structure, catalog, LANG)?.map(decode_text_string).transpose()?,
        display_title: nested(structure, catalog, &[VIEWER_PREFERENCES])?
            .map(|preferences| entry(structure, preferences, DISPLAY_DOC_TITLE)?.map(Object::as_bool).transpose())
            .transpose()?
            .flatten(),
    })
}

pub fn edit<T>(document: &Document, edit: impl FnOnce(&mut Metadata) -> Result<T, PdfError>) -> Result<(Document, T), PdfError> {
    document.revise(|prior, updates| {
        let mut metadata = read(document)?;
        let information = metadata.information.clone();
        let packet = metadata.xmp.as_ref().map(Xmp::serialize).transpose()?;
        let (language, display_title) = (metadata.language.clone(), metadata.display_title);
        let result = edit(&mut metadata)?;
        (metadata.information != information)
            .then(|| {
                let information = metadata.information.map(|dictionary| updates.try_add_object(dictionary).map(Object::Reference)).transpose()?.unwrap_or(Object::Null);
                updates.trailer.set(INFO, information);
                Ok::<_, lopdf::Error>(())
            })
            .transpose()?;
        let revised = metadata.xmp.map(|xmp| xmp.serialize()).transpose()?;
        (revised != packet || metadata.language != language || metadata.display_title != display_title)
            .then(|| {
                let reference = Scope::Document.resolve(document)?;
                let mut catalog = prior.catalog()?.clone();
                let introduces_metadata = (revised.is_some() && revised != packet) || (metadata.language.is_some() && metadata.language != language)
                    || (metadata.display_title.is_some() && metadata.display_title != display_title);
                introduces_metadata.then(|| packets::promote(document, &mut catalog));
                (revised != packet).then(|| packets::stage(prior, updates, &mut catalog, revised.as_deref().map(str::as_bytes))).transpose()?;
                (metadata.language != language).then(|| place(&mut catalog, LANG, metadata.language.map(|text| text_string(&text))));
                (metadata.display_title != display_title)
                    .then(|| {
                        let mut preferences = nested(prior, &catalog, &[VIEWER_PREFERENCES])?.cloned().unwrap_or_default();
                        place(&mut preferences, DISPLAY_DOC_TITLE, metadata.display_title.map(Object::Boolean));
                        place(&mut catalog, VIEWER_PREFERENCES, (!preferences.is_empty()).then_some(preferences.into()));
                        Ok::<_, lopdf::Error>(())
                    })
                    .transpose()?;
                updates.set_object(reference, catalog);
                Ok::<_, PdfError>(())
            })
            .transpose()?;
        Ok(result)
    })
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use packets::{edit_packet, packet_bytes, replace_packets};
pub use pieces::{fields, set_fields};
pub use value::{Step, Value};
pub use xmp::Xmp;
pub(crate) use packets::{packet, replace_packet};
pub(crate) use pieces::edited_fields;
