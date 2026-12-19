use core::borrow::Borrow;
use core::cell::LazyCell;
use core::{convert, iter, mem};
use std::collections::VecDeque;

use cavalier_contours::polyline::{self, BooleanOp, BooleanResult, BooleanResultPline, PlineBooleanOptions, PlineSource as _, PlineVertex};
use cavalier_contours::shape_algorithms::{IndexedPolyline, Shape};
use fixedbitset::FixedBitSet;
use itertools::{Either, Itertools as _};
use nalgebra::Point2;
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use spade::handles::{FixedFaceHandle, FixedVertexHandle, InnerTag};
use spade::{ConstrainedDelaunayTriangulation, DelaunayTriangulation, HasPosition, InsertionError, RefinementParameters, RefinementResult, Triangulation as _};
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use crate::paths::{Closure, flattened, spatially_indexed, surviving};
use crate::regions::{Scaling, resulting};
use crate::{PlanarError, Region};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Triangulation {
    pub mut(self) vertices: Box<[Point2<f64>]>,
    pub mut(self) triangles: Box<[[usize; 3]]>,
    pub mut(self) sites: Box<[Option<usize>]>,
    pub mut(self) refinement_complete: bool,
}

impl Triangulation {
    pub fn new<I>(region: &Region, sites: I, tolerance: StrictlyPositiveFinite, refinement: Option<RefinementParameters<f64>>) -> Result<Self, PlanarError>
    where I: IntoIterator<Item: Borrow<Point2<f64>>> {
        let (mut boundary, mut edges) = (Vec::new(), Vec::new());
        region.outlines().try_for_each(|outline| {
            let points = flattened(&outline.polyline, tolerance)?;
            let ring = boundary.len()..boundary.len() + points.len();
            boundary.extend(points.map(position));
            edges.extend(ring.circular_array_windows());
            Ok::<(), PlanarError>(())
        })?;
        let point = |coordinates: spade::Point2<f64>| Point2::from(<[f64; 2]>::from(coordinates));
        let mut crossing = Vec::new();
        let loaded = ConstrainedDelaunayTriangulation::<spade::Point2<f64>>::try_bulk_load_cdt(boundary, edges, |edge| crossing.push(edge)).map_err(|source| PlanarError::Extent { source })?;
        let mut cdt = crossing
            .into_iter()
            .map(|edge| edge.map(|index| point(loaded.vertex(FixedVertexHandle::from_index(index)).position())))
            .try_into_nonempty_iter()
            .map(NonEmptyIterator::collect::<NEVec<_>>)
            .map_or(Ok(loaded), |segments| Err(PlanarError::Crossing { segments }))?;
        let sites = prepare_sites(sites, |_, site| cdt.insert(site))?;
        let (parameters, unrefined) = refinement.map_or_else(|| (RefinementParameters::new().with_max_additional_vertices(0), true), |parameters| (parameters, false));
        let RefinementResult { excluded_faces, refinement_complete } = cdt.refine(parameters.exclude_outer_faces(true));
        let excluded = excluded_faces.iter().map(FixedFaceHandle::<InnerTag>::index).collect::<FixedBitSet>();
        let kept = cdt.inner_faces().filter(|face| !excluded.contains(face.fix().index())).map(|face| face.vertices().map(|vertex| vertex.fix().index())).collect_vec();
        let used = kept.iter().flatten().copied().collect::<FixedBitSet>();
        let mut slots = vec![0; cdt.num_vertices()];
        let vertices = used
            .ones()
            .enumerate()
            .map(|(slot, index)| {
                slots[index] = slot;
                point(cdt.vertex(FixedVertexHandle::from_index(index)).position())
            })
            .collect();
        Ok(Self {
            vertices,
            triangles: kept.into_iter().map(|corners| corners.map(|vertex| slots[vertex])).collect(),
            sites: sites.into_iter().map(|vertex| used.contains(vertex.index()).then_some(slots[vertex.index()])).collect(),
            refinement_complete: unrefined || refinement_complete,
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn voronoi<I>(sites: I, boundary: &Region, tolerance: StrictlyPositiveFinite) -> Result<Vec<Region>, PlanarError>
where I: IntoIterator<Item: Borrow<Point2<f64>>> {
    let shape = &boundary.shape;
    let sites = prepare_sites(sites, |index, point| spade::validate_vertex(&point).map(|()| Site { index, point }))?;
    let site_count = sites.len();
    let triangulation = DelaunayTriangulation::<Site>::bulk_load_stable(sites).map_err(|source| PlanarError::Extent { source })?;
    let Shape { ccw_plines: bodies, cw_plines: holes, plines_index } = shape;
    let rectangle =
        plines_index.bounds().map(|extent| [(extent.min_x, extent.min_y), (extent.max_x, extent.min_y), (extent.max_x, extent.max_y), (extent.min_x, extent.max_y)].map(|(x, y)| Point2::new(x, y)));
    let scaling = Scaling::of(boundary.outlines().map(|outline| &outline.polyline));
    let framed_bodies = bodies.iter().map(|ring| LazyCell::new(move || scaling.indexed(ring))).collect_vec();
    let framed_holes = holes.iter().map(|ring| LazyCell::new(move || scaling.indexed(ring))).collect_vec();
    let (pos_equal_eps, restored) = (scaling.length(tolerance.get()), scaling.inverse());
    let mut stack = Vec::new();
    let mut clipped = |cell: IndexedPolyline<f64>| {
        let framed = scaling.outline(&cell.polyline);
        let (near, nearby): (Vec<_>, Vec<_>) = cell
            .spatial_index
            .bounds()
            .into_iter()
            .flat_map(|extent| plines_index.query_with_stack(extent.min_x, extent.min_y, extent.max_x, extent.max_y, &mut stack))
            .partition_map(|index| index.checked_sub(bodies.len()).map_or(Either::Left(index), Either::Right));
        let carving = nearby.into_iter().map(|hole| (boundary.owners[hole], &framed_holes[hole].polyline)).into_group_map();
        let (kept, carved): (Vec<_>, Vec<_>) = near
            .into_iter()
            .flat_map(|body| {
                let inside = boolean(&framed_bodies[body], &framed, BooleanOp::And, pos_equal_eps).pos_plines;
                subtract_holes(inside, carving.get(&body).map_or(&[], Vec::as_slice), pos_equal_eps)
            })
            .partition_map(convert::identity);
        resulting(kept.iter().map(|piece| restored.vertices(piece)), carved.iter().map(|piece| restored.vertices(piece)), tolerance)
    };
    let (mut cell, mut scratch) = (Vec::new(), Vec::new());
    let bisected = |site: spade::Point2<f64>, other: spade::Point2<f64>, polygon: &mut Vec<Point2<f64>>, buffer: &mut Vec<Point2<f64>>| {
        let middle = Point2::new(site.x.midpoint(other.x), site.y.midpoint(other.y));
        let axis = Point2::new(other.x, other.y) - Point2::new(site.x, site.y);
        let normal = axis / axis.amax();
        buffer.clear();
        buffer.extend(polygon.iter().copied().circular_array_windows().flat_map(|[from, to]| {
            let (start, end) = (normal.dot(&(from - middle)), normal.dot(&(to - middle)));
            iter::chain(((start < 0.0 && end > 0.0) || (end < 0.0 && start > 0.0)).then(|| from.lerp(&to, start / (start - end))), (end <= 0.0).then_some(to))
        }));
        mem::swap(polygon, buffer);
    };
    let mut regions = iter::repeat_with(Region::empty).take(site_count).collect_vec();
    triangulation.vertices().try_for_each(|vertex| {
        regions[vertex.data().index] = match rectangle {
            _ if vertex.out_edge().is_none() => boundary.clone(),
            Some(corners) => {
                cell.clear();
                cell.extend(corners);
                vertex.out_edges().for_each(|edge| bisected(vertex.position(), edge.to().position(), &mut cell, &mut scratch));
                surviving::<{ Closure::Closed }>(cell.iter().map(|corner| PlineVertex::new(corner.x, corner.y, 0.0)), tolerance)?.map_or_else(|| Ok(Region::empty()), &mut clipped)?
            }
            None => Region::empty(),
        };
        Ok::<(), PlanarError>(())
    })?;
    Ok(regions)
}

fn subtract_holes<'holes>(
    pieces: Vec<BooleanResultPline<polyline::Polyline<f64>>>,
    holes: &'holes [&polyline::Polyline<f64>],
    reach: f64,
) -> impl Iterator<Item = Either<polyline::Polyline<f64>, polyline::Polyline<f64>>> + 'holes {
    let mut pending = iter::zip(pieces, iter::repeat(0)).collect::<VecDeque<_>>();
    iter::from_fn(move || {
        let (piece, index) = pending.pop_front()?;
        Some(match holes.get(index) {
            None => Either::Left(iter::once(Either::Left(piece.pline))),
            Some(hole) => {
                let BooleanResult { pos_plines, neg_plines, .. } = boolean(&spatially_indexed(piece.pline), hole, BooleanOp::Not, reach);
                pending.extend(iter::zip(pos_plines, iter::repeat(index + 1)));
                Either::Right(neg_plines.into_iter().map(|cutout| Either::Right(cutout.pline)))
            }
        })
    })
    .flatten()
}

fn boolean(source: &IndexedPolyline<f64>, other: &polyline::Polyline<f64>, operation: BooleanOp, pos_equal_eps: f64) -> BooleanResult<polyline::Polyline<f64>> {
    source.polyline.boolean_opt(other, operation, &PlineBooleanOptions { pline1_aabb_index: Some(&source.spatial_index), pos_equal_eps, collapsed_area_eps: None })
}

struct Site {
    index: usize,
    point: spade::Point2<f64>,
}

impl HasPosition for Site {
    type Scalar = f64;

    fn position(&self) -> spade::Point2<f64> { self.point }
}

fn prepare_sites<T>(sites: impl IntoIterator<Item: Borrow<Point2<f64>>>, mut insert: impl FnMut(usize, spade::Point2<f64>) -> Result<T, InsertionError>) -> Result<Vec<T>, PlanarError> {
    sites
        .into_iter()
        .enumerate()
        .map(|(site, point)| insert(site, position(*point.borrow())).map_err(|source| (site, source)))
        .collect::<Validated<_, _>>()
        .ok()
        .map_err(|sites| PlanarError::Insertion { sites })
}

fn position(point: impl Into<[f64; 2]>) -> spade::Point2<f64> { spade::mitigate_underflow(point.into().into()) }
