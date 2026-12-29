use core::ops::RangeBounds;
use std::collections::btree_map::Entry;

use hayro_syntax::object::dict::keys;
use kurbo::{Affine, Point, Vec2};
use lopdf::{Dictionary, Object, ObjectId};
use nalgebra::{Matrix2, MatrixXx2};

use crate::objects::{entry, graph, listed};
use crate::{Document, PdfError};

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "geospatial")]
mod coordinates;
#[cfg(feature = "geospatial")]
pub mod geospatial;
pub mod rectilinear;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REGISTRATION]

fn inverse_point(transform: Affine, point: Point) -> Point { transform.with_translation(Vec2::ZERO).inverse() * (point - transform.translation()) }

pub(crate) fn fit(points: &(impl ExactSizeIterator<Item = (Point, Point)> + Clone), full_rank: impl FnOnce(Matrix2<f64>, Matrix2<f64>) -> bool) -> Option<Affine> {
    (points.len() >= 3).then_some(())?;
    let count = points.len() as f64;
    let first = points.clone().next()?;
    let center = |axis: fn((Point, Point)) -> Point| {
        let origin = axis(first);
        let offsets = points.clone().map(|pair| axis(pair) - origin);
        let mean = offsets.clone().map(|offset| offset / count).sum::<Vec2>();
        let mut matrix = MatrixXx2::from_row_iterator(
            points.len(),
            offsets.flat_map(|offset| {
                let Vec2 { x, y } = offset - mean;
                [x, y]
            }),
        );
        let scale = matrix.amax();
        (scale.is_finite() && scale > 0.0).then(|| {
            matrix.unscale_mut(scale);
            (origin.to_vec2() + mean, scale, matrix)
        })
    };
    let (source_center, source_scale, source) = center(|pair| pair.0)?;
    let (target_center, target_scale, mut target) = center(|pair| pair.1)?;
    let qr = source.qr();
    qr.q_tr_mul(&mut target);
    let upper = qr.unpack_r().fixed_view::<2, 2>(0, 0).into_owned();
    let linear = upper.solve_upper_triangular(&target.fixed_rows::<2>(0))?;
    full_rank(upper, linear).then(|| {
        let [[xx, yx], [xy, yy]]: [[f64; 2]; 2] = linear.into();
        Affine::new([xx, xy, yx, yy, 0.0, 0.0]).then_scale(target_scale / source_scale).pre_translate(-source_center).then_translate(target_center)
    })
}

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
            let mut views = listed(prior, page, keys::VP)?.unwrap_or_default().to_vec();
            views.push(viewport.into());
            page.set(keys::VP, views);
        }
    }
    Ok(())
}
