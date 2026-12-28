use std::borrow::Cow;

use hayro_syntax::object::dict::keys::{DISPLAY_DOC_TITLE, INFO, LANG, VIEWER_PREFERENCES};
use lopdf::{Dictionary, Object, decode_text_string, text_string};

use crate::objects::{entry, nested, place};
use crate::{Document, PdfError, Scope};

// --- [MODULES] -------------------------------------------------------------------------

mod packets;
mod pieces;
mod value;
mod xmp;

// --- [TYPES] ---------------------------------------------------------------------------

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
        display_title: nested(structure, catalog, &[VIEWER_PREFERENCES])?.map(|preferences| entry(structure, preferences, DISPLAY_DOC_TITLE)?.map(Object::as_bool).transpose()).transpose()?.flatten(),
    })
}

pub fn edit<T>(document: &Document, edit: impl FnOnce(&mut Metadata) -> Result<T, PdfError>) -> Result<(Document, T), PdfError> {
    document.revise(|prior, updates| {
        let mut metadata = read(document)?;
        let packet = metadata.xmp.clone();
        let (language, display_title) = (metadata.language.clone(), metadata.display_title);
        let result = edit(&mut metadata)?;

        (metadata.information.as_ref() != nested(prior, &prior.trailer, &[INFO])?)
            .then(|| {
                let information = metadata.information.map(|dictionary| updates.try_add_object(dictionary).map(Object::Reference)).transpose()?.unwrap_or(Object::Null);
                updates.trailer.set(INFO, information);
                Ok::<_, lopdf::Error>(())
            })
            .transpose()?;

        let mut catalog = Cow::Borrowed(prior.catalog()?);
        let installed = Xmp::apply(packet.as_ref(), metadata.xmp.as_ref(), |bytes| packets::stage(prior, updates, catalog.to_mut(), bytes))?;
        let language_changed = metadata.language != language;
        let title_changed = metadata.display_title != display_title;
        language_changed.then(|| place(catalog.to_mut(), LANG, metadata.language.as_deref().map(text_string)));
        title_changed
            .then(|| {
                let mut preferences = nested(prior, &catalog, &[VIEWER_PREFERENCES])?.cloned().unwrap_or_default();
                place(&mut preferences, DISPLAY_DOC_TITLE, metadata.display_title.map(Object::Boolean));
                place(catalog.to_mut(), VIEWER_PREFERENCES, (!preferences.is_empty()).then_some(preferences.into()));
                Ok::<_, lopdf::Error>(())
            })
            .transpose()?;

        match catalog {
            Cow::Borrowed(_) => Ok(result),
            Cow::Owned(updated) => {
                updates.set_object(Scope::Document.resolve(document)?, updated);
                (installed == Some(true) || (language_changed && metadata.language.is_some()) || (title_changed && metadata.display_title.is_some()))
                    .then(|| packets::promote(prior, updates))
                    .transpose()?;
                Ok(result)
            }
        }
    })
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub use packets::{edit_packet, packet_bytes, replace_packets};
pub(crate) use packets::{packet, replace_packet};
pub(crate) use pieces::edited_fields;
pub use pieces::{edit_fields, fields, fields_at, set_fields};
pub use value::{Step, Value};
pub use xmp::Xmp;
