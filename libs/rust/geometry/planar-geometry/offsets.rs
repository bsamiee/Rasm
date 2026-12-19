use core::iter;

use cavalier_contours::polyline::{self, CoincidentSegmentBehavior, PlineOffsetOptions, PlineSource as _, TouchingLoopBehavior};
use cavalier_contours::shape_algorithms::{IndexedPolyline, OffsetLoop, Shape, ShapeOffsetOptions};
use either::Either;
use itertools::Itertools as _;
use typed_floats::tf64::{NonNaNFinite, StrictlyPositiveFinite};

use crate::paths::{Closure, Polyline, measured, signed_area, spatially_indexed, surviving};
use crate::regions::{Scaling, loop_index, resulting};
use crate::{PlanarError, Region};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn parallel(
    polyline: &Polyline<{ Closure::Open }>,
    distance: NonNaNFinite,
    tolerance: StrictlyPositiveFinite,
    touching_loop_behavior: TouchingLoopBehavior,
    coincident_segment_behavior: CoincidentSegmentBehavior,
) -> Result<Vec<Polyline<{ Closure::Open }>>, PlanarError> {
    let scaling = Scaling::of([&polyline.outline.polyline]);
    let restored = scaling.inverse();
    offset(&scaling.indexed(&polyline.outline), scaling.length(distance.get()), scaling.length(tolerance.get()), touching_loop_behavior, coincident_segment_behavior)
        .iter()
        .filter_map(|outline| surviving::<{ Closure::Open }>(restored.vertices(outline), tolerance).map(|kept| kept.map(measured)).transpose())
        .collect()
}

pub fn offset_region(region: &Region, distance: NonNaNFinite, tolerance: StrictlyPositiveFinite) -> Result<Region, PlanarError> {
    let scaling = Scaling::of(region.outlines().map(|ring| &ring.polyline));
    let shape = scaling.shape(region);
    let Shape { ccw_plines: bodies, cw_plines: holes, .. } = shape.as_ref();
    let (reach, signed) = (scaling.length(tolerance.get()), scaling.length(distance.get()));
    let options = ShapeOffsetOptions { pos_equal_eps: reach, offset_dist_eps: reach, slice_join_eps: reach };
    let (grown, carved): (Vec<_>, Vec<_>) = iter::chain(bodies, holes)
        .enumerate()
        .flat_map(|(parent, ring)| {
            let hole = parent >= bodies.len();
            offset(ring, signed, reach, TouchingLoopBehavior::Separate, CoincidentSegmentBehavior::Preserve).into_iter().filter(|outline| outline.is_closed() && outline.vertex_count() > 1).filter_map(
                move |outline| {
                    let area = signed_area(&outline);
                    ((area < 0.0) == hole || signed == 0.0 || signed.is_sign_positive() == hole).then(|| (area, OffsetLoop { parent_loop_idx: parent, indexed_pline: spatially_indexed(outline) }))
                },
            )
        })
        .partition_map(|(area, ring)| match area {
            area if area < 0.0 => Either::Right(ring),
            _ => Either::Left(ring),
        });
    let plines_index = loop_index(iter::chain(&grown, &carved).map(|ring| &ring.indexed_pline), grown.len() + carved.len()).map_err(|source| PlanarError::OffsetIndex { source })?;
    let crossings = shape.find_intersects_between_offset_loops(&grown, &carved, &plines_index, reach);
    let (intact, slices): (Vec<_>, Vec<_>) =
        shape.create_valid_slices_from_intersects(&grown, &carved, &crossings, signed, &options).into_iter().partition(|slice| slice.v_data.updated_start.pos() == slice.v_data.end_point);
    let Shape { ccw_plines: stitched, cw_plines: cut, .. } = shape.stitch_slices_together(&slices, &grown, &carved, reach, reach);
    let restored = scaling.inverse();
    resulting(
        iter::chain(&stitched, intact.iter().filter_map(|slice| grown.get(slice.source_idx).map(|ring| &ring.indexed_pline))).map(|outline| restored.vertices(&outline.polyline)),
        iter::chain(&cut, intact.iter().filter_map(|slice| carved.get(slice.source_idx.checked_sub(grown.len())?).map(|ring| &ring.indexed_pline))).map(|outline| restored.vertices(&outline.polyline)),
        tolerance,
    )
}

fn offset(
    outline: &IndexedPolyline<f64>,
    distance: f64,
    reach: f64,
    touching_loop_behavior: TouchingLoopBehavior,
    coincident_segment_behavior: CoincidentSegmentBehavior,
) -> Vec<polyline::Polyline<f64>> {
    outline.polyline.parallel_offset_opt(distance, &PlineOffsetOptions {
        aabb_index: Some(&outline.spatial_index),
        handle_self_intersects: false,
        pos_equal_eps: reach,
        offset_dist_eps: reach,
        touching_loop_behavior,
        coincident_segment_behavior,
    })
}
