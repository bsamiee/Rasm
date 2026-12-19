use core::iter;

use cavalier_contours::polyline::{self, CoincidentSegmentBehavior, PlineOffsetOptions, PlineOrientation, PlineSource as _, TouchingLoopBehavior};
use cavalier_contours::shape_algorithms::{IndexedPolyline, OffsetLoop, Shape, ShapeOffsetOptions};
use itertools::Itertools as _;
use typed_floats::tf64::{NonNaNFinite, StrictlyPositiveFinite};

use crate::paths::{Closure, Polyline, measured, surviving};
use crate::regions::{Scaling, resulting};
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
    let rings = iter::chain(&region.shape.ccw_plines, &region.shape.cw_plines).map(|ring| &ring.polyline);
    let scaling = Scaling::of(rings.clone());
    let shape = &Shape::from_plines(rings.map(|outline| scaling.outline(outline)));
    let Shape { ccw_plines: bodies, cw_plines: holes, .. } = shape;
    let (reach, signed) = (scaling.length(tolerance.get()), scaling.length(distance.get()));
    let (positive, negative): (Vec<_>, Vec<_>) = iter::chain(bodies.iter().map(|ring| (PlineOrientation::CounterClockwise, ring)), holes.iter().map(|ring| (PlineOrientation::Clockwise, ring)))
        .enumerate()
        .flat_map(|(parent, (role, ring))| {
            let shrinking = (signed > 0.0) == (role == PlineOrientation::CounterClockwise);
            offset(ring, signed, reach, TouchingLoopBehavior::Separate, CoincidentSegmentBehavior::Preserve)
                .into_iter()
                .filter(move |outline| outline.vertex_count() > 1 && (outline.orientation() == role || !shrinking))
                .map(move |outline| (parent, outline))
        })
        .partition(|(_, outline)| outline.orientation() == PlineOrientation::CounterClockwise);
    let ((grown_parents, grown), (carved_parents, carved)): ((Vec<_>, Vec<_>), (Vec<_>, Vec<_>)) = (positive.into_iter().unzip(), negative.into_iter().unzip());
    let Shape { ccw_plines: grown, cw_plines: carved, plines_index } = Shape::from_plines(iter::chain(grown, carved));
    let looped = |origins: Vec<usize>, loops: Vec<IndexedPolyline<f64>>| iter::zip(origins, loops).map(|(parent_loop_idx, indexed_pline)| OffsetLoop { parent_loop_idx, indexed_pline }).collect_vec();
    let (grown, carved) = (looped(grown_parents, grown), looped(carved_parents, carved));
    let crossings = shape.find_intersects_between_offset_loops(&grown, &carved, &plines_index, reach);
    let slices = shape.create_valid_slices_from_intersects(&grown, &carved, &crossings, signed, &ShapeOffsetOptions { pos_equal_eps: reach, offset_dist_eps: reach, slice_join_eps: reach });
    let Shape { ccw_plines: stitched, cw_plines: cut, .. } = shape.stitch_slices_together(&slices, &grown, &carved, reach, reach);
    let restored = scaling.inverse();
    resulting(stitched.iter().map(|outline| restored.vertices(&outline.polyline)), cut.iter().map(|outline| restored.vertices(&outline.polyline)), tolerance)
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
