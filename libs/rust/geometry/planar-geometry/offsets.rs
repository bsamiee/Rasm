use core::iter;

use cavalier_contours::polyline::{CoincidentSegmentBehavior, PlineOffsetOptions, PlineSource as _, TouchingLoopBehavior};
use cavalier_contours::shape_algorithms::{OffsetLoop, Shape, ShapeOffsetOptions};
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
    let outline = scaling.indexed(&polyline.outline);
    let restored = scaling.inverse();
    let reach = scaling.length(tolerance.get());
    outline
        .polyline
        .parallel_offset_opt(scaling.length(distance.get()), &PlineOffsetOptions {
            aabb_index: Some(&outline.spatial_index),
            handle_self_intersects: false,
            pos_equal_eps: reach,
            offset_dist_eps: reach,
            touching_loop_behavior,
            coincident_segment_behavior,
        })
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
    let candidates = iter::chain(bodies, holes).enumerate().flat_map(|(parent, ring)| {
        let opts = PlineOffsetOptions {
            aabb_index: Some(&ring.spatial_index),
            pos_equal_eps: reach,
            offset_dist_eps: reach,
            touching_loop_behavior: TouchingLoopBehavior::Separate,
            ..PlineOffsetOptions::default()
        };
        ring.polyline.parallel_offset_opt(signed, &opts).into_iter().filter(|outline| outline.is_closed() && outline.vertex_count() > 1).filter_map(move |outline| {
            let area = signed_area(&outline);
            let make_loop = || OffsetLoop { parent_loop_idx: parent, indexed_pline: spatially_indexed(outline) };
            match area {
                area if area < 0.0 && signed > 0.0 && parent < bodies.len() => None,
                area if area < 0.0 => Some(Either::Right(make_loop())),
                _ if signed < 0.0 && parent >= bodies.len() => None,
                _ => Some(Either::Left(make_loop())),
            }
        })
    });

    let (grown, carved): (Vec<_>, Vec<_>) = candidates.partition_map(core::convert::identity);
    let plines_index = loop_index(iter::chain(&grown, &carved).map(|ring| &ring.indexed_pline), grown.len() + carved.len()).map_err(|source| PlanarError::OffsetIndex { source })?;
    let crossings = shape.find_intersects_between_offset_loops(&grown, &carved, &plines_index, reach);
    let mut slices = shape.create_valid_slices_from_intersects(&grown, &carved, &crossings, signed, &options);
    let intact = slices.extract_if(.., |slice| slice.v_data.updated_start.pos() == slice.v_data.end_point).map(|slice| slice.source_idx).collect_vec();
    let Shape { ccw_plines: stitched, cw_plines: cut, .. } = shape.stitch_slices_together(&slices, &grown, &carved, reach, reach);

    let restored = scaling.inverse();
    resulting(
        iter::chain(&stitched, intact.iter().filter_map(|&index| grown.get(index).map(|ring| &ring.indexed_pline))).map(|outline| restored.vertices(&outline.polyline)),
        iter::chain(&cut, intact.iter().filter_map(|&index| index.checked_sub(grown.len()).map(|hole| &carved[hole].indexed_pline))).map(|outline| restored.vertices(&outline.polyline)),
        tolerance,
    )
}
