use std::collections::btree_map::Entry;

use hayro_syntax::object::dict::keys;
use lopdf::{Dictionary, Object, ObjectId};

use crate::objects::entry;
use crate::{Document, PdfError};

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "geospatial")]
pub mod geospatial;

pub mod rectilinear;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn append_viewports(
    document: &Document,
    additions: Vec<(ObjectId, Dictionary)>,
    configure: impl FnOnce(&lopdf::Document) -> Result<Option<Dictionary>, PdfError>,
) -> Result<Document, PdfError> {
    match additions.as_slice() {
        [] => Ok(document.clone()),
        _ => document.revise(|prior, delta| {
            additions.into_iter().try_for_each(|(id, viewport)| {
                let sheet = match delta.objects.entry(id) {
                    Entry::Occupied(sheet) => sheet.into_mut(),
                    Entry::Vacant(slot) => {
                        let mut sheet = prior.get_dictionary(id)?.clone();
                        let viewports = entry(prior, &sheet, keys::VP)?.map(Object::as_array).transpose()?.cloned().unwrap_or_default();
                        sheet.set(keys::VP, viewports);
                        slot.insert(Object::Dictionary(sheet))
                    }
                };
                sheet.as_dict_mut()?.get_mut(keys::VP)?.as_array_mut()?.push(viewport.into());
                Ok::<_, PdfError>(())
            })?;
            configure(prior)?.map(|catalog| {
                let root = prior.trailer.get(keys::ROOT)?.as_reference()?;
                delta.set_object(root, catalog);
                Ok::<_, lopdf::Error>(())
            }).transpose()?;
            Ok(())
        }).map(|(document, ())| document),
    }
}

