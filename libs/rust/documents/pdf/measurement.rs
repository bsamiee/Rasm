use core::ops::RangeBounds;
use std::collections::btree_map::Entry;

use hayro_syntax::object::dict::keys;
use lopdf::{Dictionary, Object, ObjectId};

use crate::objects::{entry, graph};
use crate::{Document, PdfError};

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "geospatial")]
pub mod geospatial;
pub mod rectilinear;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn promote(document: &mut lopdf::Document, ids: impl RangeBounds<ObjectId>) -> Result<(), PdfError> {
    let edited = projected(document, document.objects.range(ids))?;
    document.objects.extend(edited);
    Ok(())
}

pub(crate) fn upgrade(source: &lopdf::Document, delta: &mut lopdf::Document) -> Result<(), PdfError> {
    let objects = source.objects.iter().map(|(id, value)| (id, delta.objects.get(id).unwrap_or(value)));
    let edited = projected(source, objects)?;
    delta.objects.extend(edited);
    Ok(())
}

fn projected<'object>(
    source: &lopdf::Document,
    objects: impl Iterator<Item = (&'object ObjectId, &'object Object)>,
) -> Result<Vec<(ObjectId, Object)>, PdfError> {
    let mut convert = |fields: &Dictionary| {
        match fields.has(b"GPTS") && matches!(entry(source, fields, keys::SUBTYPE)?.map(Object::as_name).transpose()?, Some(b"GEO")) {
            false => Ok(None),
            true => {
                #[cfg(feature = "geospatial")]
                {
                    let mut measure = fields.clone();
                    geospatial::promote(&mut measure, source).map_err(|error| PdfError::Projection(Box::new(error)))?;
                    Ok((measure != *fields).then_some(measure))
                }
                #[cfg(not(feature = "geospatial"))]
                {
                    let gcs = crate::objects::nested(source, fields, &[b"GCS"])?.ok_or(PdfError::Projection)?;
                    matches!(entry(source, gcs, keys::TYPE)?.map(Object::as_name).transpose()?, Some(b"GEOGCS")).then_some(None).ok_or(PdfError::Projection)
                }
            }
        }
    };
    objects.filter_map(|(&id, value)| graph::changed(value, &mut convert).transpose().map(|object| object.map(|value| (id, value)))).collect()
}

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

