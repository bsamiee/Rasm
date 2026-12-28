use core::ops::RangeBounds;
use std::collections::btree_map::Entry;

use hayro_syntax::object::dict::keys;
use lopdf::{Dictionary, Object, ObjectId};

use crate::objects::{entry, graph};
use crate::{Document, PdfError};

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "geospatial")]
mod coordinates;
#[cfg(feature = "geospatial")]
pub mod geospatial;
pub mod rectilinear;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROJECTION]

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

fn projected<'object>(source: &lopdf::Document, objects: impl Iterator<Item = (&'object ObjectId, &'object Object)>) -> Result<Vec<(ObjectId, Object)>, PdfError> {
    let mut convert = |fields: &Dictionary| match fields {
        measure if (measure.has(b"GPTS") || measure.has(b"PCSM")) && matches!(entry(source, measure, keys::SUBTYPE)?.map(Object::as_name).transpose()?, Some(b"GEO")) => cfg_select! {
            feature = "geospatial" => geospatial::promote(measure, source).map_err(|error| PdfError::Projection(Box::new(error))),
            _ => {{
                let gcs = crate::objects::nested(source, measure, &[b"GCS"])?.ok_or(PdfError::Projection)?;
                (gcs.get_deref(keys::TYPE, source)?.as_name()? == b"GEOGCS").ok_or(PdfError::Projection)?;
                Ok(None)
            }}
        },
        _ => Ok(None),
    };
    objects.filter_map(|(&id, value)| graph::changed(value, &mut convert).transpose().map(|result| result.map(|updated| (id, updated)))).collect()
}

// --- [VIEWPORTS]

fn append_viewports(document: &Document, additions: Vec<(ObjectId, Dictionary)>, configure: impl FnOnce(&lopdf::Document) -> Result<Option<Dictionary>, PdfError>) -> Result<Document, PdfError> {
    match additions {
        [] => Ok(document.clone()),
        additions => document
            .revise(|prior, delta| {
                additions.into_iter().try_for_each(|(id, viewport)| append(prior, delta, id, viewport))?;
                configure(prior)?
                    .map(|catalog| {
                        let root = prior.trailer.get(keys::ROOT)?.as_reference()?;
                        delta.set_object(root, catalog);
                        Ok::<_, lopdf::Error>(())
                    })
                    .transpose()?;
                Ok(())
            })
            .map(|(document, ())| document),
    }
}

fn append(prior: &lopdf::Document, delta: &mut lopdf::Document, id: ObjectId, viewport: Dictionary) -> Result<(), lopdf::Error> {
    let page = match delta.objects.entry(id) {
        Entry::Occupied(page) => page.into_mut(),
        Entry::Vacant(slot) => slot.insert(Object::Dictionary(prior.get_dictionary(id)?.clone())),
    }
    .as_dict_mut()?;
    match page.as_hashmap_mut().get_mut(keys::VP) {
        Some(Object::Array(views)) => views.push(viewport.into()),
        _ => {
            let mut views = entry(prior, page, keys::VP)?.map(Object::as_array).transpose()?.cloned().unwrap_or_default();
            views.push(viewport.into());
            page.set(keys::VP, views);
        }
    }
    Ok(())
}
