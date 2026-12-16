use core::borrow::Borrow;
use core::{convert, iter, slice};

use cavalier_contours::polyline::{BooleanOp, BooleanResult, PlineBooleanOptions, PlineSource as _, PlineVertex};
use cavalier_contours::shape_algorithms::{IndexedPolyline, Shape};
use itertools::{Either, Itertools as _, iproduct};
use nalgebra::{Point2, Vector2};
use spade::{DelaunayTriangulation, Triangulation as _};
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use crate::{Closure, PlanarError, Region, Scaling, position, resulting, surviving};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn voronoi<I>(sites: I, boundary: &Region, tolerance: StrictlyPositiveFinite) -> Result<Vec<Region>, PlanarError>
where I: IntoIterator<Item: Borrow<Point2<f64>>> {
    let shape = &boundary.shape;
    let sites = sites
        .into_iter()
        .enumerate()
        .map(|(site, point)| {
            let located = position(*point.borrow());
            spade::validate_vertex(&located).map(|()| located).map_err(|source| (site, source))
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
        .map_err(|sites| PlanarError::Insertion { sites })?;
    let bounds = sites
        .iter()
        .map(|site| Point2::new(site.x, site.y))
        .chain(shape.plines_index.bounds().into_iter().flat_map(|extent| [Point2::new(extent.min_x, extent.min_y), Point2::new(extent.max_x, extent.max_y)]));
    let frame = bounds.clone().reduce(|left, right| left.inf(&right)).zip(bounds.reduce(|left, right| left.sup(&right))).map(|(lower, upper)| {
        let center = nalgebra::center(&lower, &upper);
        (center, 4.0 * nalgebra::distance(&center, &upper))
    });
    let triangulation = DelaunayTriangulation::<spade::Point2<f64>>::bulk_load(
        sites.iter().copied().chain(frame.into_iter().flat_map(|(center, reach)| iproduct!([-reach, reach], [-reach, reach]).map(move |(x, y)| position(center + Vector2::new(x, y))))).collect(),
    )
    .map_err(|source| PlanarError::Extent { source })?;
    let located = sites.iter().map(|&site| triangulation.locate_vertex(site)).collect_vec();
    let claimed = located.iter().enumerate().filter_map(|(site, handle)| handle.map(|handle| (handle.fix().index(), site))).into_grouping_map().min();
    let Shape { ccw_plines: bodies, cw_plines: holes, plines_index } = shape;
    let cells = located
        .into_iter()
        .enumerate()
        .map(|(site, handle)| {
            handle
                .filter(|handle| claimed.get(&handle.fix().index()) == Some(&site))
                .and_then(|handle| handle.as_voronoi_face().adjacent_edges().map(|edge| edge.from().position()).collect::<Option<Vec<_>>>())
                .map(|corners| surviving::<{ Closure::Closed }>(corners.into_iter().map(|corner| PlineVertex::new(corner.x, corner.y, 0.0)), tolerance))
                .transpose()
                .map(Option::flatten)
        })
        .collect::<Result<Vec<_>, _>>()?;
    let scaling = Scaling::of(iter::chain(cells.iter().flatten(), iter::chain(bodies, holes)).map(|outline| &outline.polyline));
    let (framed_bodies, framed_holes) = (bodies.iter().map(|ring| scaling.indexed(&ring.polyline)).collect_vec(), holes.iter().map(|ring| scaling.indexed(&ring.polyline)).collect_vec());
    let (pos_equal_eps, restored) = (scaling.length(tolerance.get()), scaling.inverse());
    let clip = |sources: &[IndexedPolyline<f64>], other: &IndexedPolyline<f64>, operation: BooleanOp| -> (Vec<_>, Vec<_>) {
        sources
            .iter()
            .flat_map(|source| {
                let BooleanResult { pos_plines: kept, neg_plines: carved, .. } =
                    source.polyline.boolean_opt(&other.polyline, operation, &PlineBooleanOptions { pline1_aabb_index: Some(&source.spatial_index), pos_equal_eps, collapsed_area_eps: None });
                iter::chain(kept.into_iter().map(|piece| Either::Left(IndexedPolyline::new(piece.pline))), carved.into_iter().map(|piece| Either::Right(piece.pline)))
            })
            .partition_map(convert::identity)
    };
    let clipped = |cell: IndexedPolyline<f64>| {
        let framed = scaling.indexed(&cell.polyline);
        let (near, nearby): (Vec<_>, Vec<_>) = cell
            .spatial_index
            .bounds()
            .into_iter()
            .flat_map(|extent| plines_index.query_iter(extent.min_x, extent.min_y, extent.max_x, extent.max_y))
            .partition_map(|index| index.checked_sub(bodies.len()).map_or(Either::Left(index), Either::Right));
        let carving = nearby.into_iter().map(|hole| (boundary.owners[hole], &framed_holes[hole])).into_group_map();
        let (kept, carved): (Vec<_>, Vec<_>) = near
            .into_iter()
            .map(|body| {
                let (inside, _) = clip(slice::from_ref(&framed), &framed_bodies[body], BooleanOp::And);
                carving.get(&body).into_iter().flatten().fold((inside, Vec::new()), |(pieces, mut carved), hole| {
                    let (kept, cut) = clip(&pieces, hole, BooleanOp::Not);
                    carved.extend(cut);
                    (kept, carved)
                })
            })
            .unzip();
        resulting(kept.iter().flatten().map(|piece| restored.vertices(&piece.polyline)), carved.iter().flatten().map(|hole| restored.vertices(hole)), tolerance)
    };
    cells.into_iter().map(|cell| cell.map_or_else(|| Ok(Region { shape: Shape::empty(), owners: Vec::new() }), clipped)).collect()
}
