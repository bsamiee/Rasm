use core::borrow::Borrow;
use core::{convert, iter, mem, slice};

use cavalier_contours::polyline::{BooleanOp, BooleanResult, PlineBooleanOptions, PlineSource as _, PlineVertex};
use cavalier_contours::shape_algorithms::{IndexedPolyline, Shape};
use fixedbitset::FixedBitSet;
use itertools::{Either, Itertools};
use nalgebra::Point2;
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use spade::handles::{FixedFaceHandle, FixedVertexHandle, InnerTag};
use spade::{ConstrainedDelaunayTriangulation, DelaunayTriangulation, InsertionError, RefinementParameters, RefinementResult, Triangulation as _};
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use crate::paths::{Closure, flattened, surviving};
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
        let Shape { ccw_plines: bodies, cw_plines: holes, .. } = &region.shape;
        let loops = iter::chain(bodies, holes).map(|outline| flattened(&outline.polyline, tolerance)).collect::<Result<Vec<_>, _>>()?;
        let edges = loops
            .iter()
            .scan(0_usize, |start, points| {
                let ring = *start..*start + points.len();
                *start = ring.end;
                Some(ring)
            })
            .flat_map(Itertools::circular_array_windows)
            .collect();
        let point = |coordinates: spade::Point2<f64>| Point2::from(<[f64; 2]>::from(coordinates));
        let mut crossing = Vec::new();
        let boundary = loops.into_iter().flatten().map(position).collect();
        let loaded = ConstrainedDelaunayTriangulation::<spade::Point2<f64>>::try_bulk_load_cdt(boundary, edges, |edge| crossing.push(edge)).map_err(|source| PlanarError::Extent { source })?;
        let mut cdt = crossing
            .into_iter()
            .map(|edge| edge.map(|index| point(loaded.vertex(FixedVertexHandle::from_index(index)).position())))
            .try_into_nonempty_iter()
            .map(NonEmptyIterator::collect::<NEVec<_>>)
            .map_or(Ok(loaded), |segments| Err(PlanarError::Crossing { segments }))?;
        let sites = prepare_sites(sites, |site| cdt.insert(site))?;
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
    let sites = prepare_sites(sites, |point| spade::validate_vertex(&point).map(|()| point))?;
    let triangulation = DelaunayTriangulation::<spade::Point2<f64>>::bulk_load(sites.clone()).map_err(|source| PlanarError::Extent { source })?;
    let Shape { ccw_plines: bodies, cw_plines: holes, plines_index } = shape;
    let rectangle =
        plines_index.bounds().map(|extent| [(extent.min_x, extent.min_y), (extent.max_x, extent.min_y), (extent.max_x, extent.max_y), (extent.min_x, extent.max_y)].map(|(x, y)| Point2::new(x, y)));
    let scaling = Scaling::of(iter::chain(bodies, holes).map(|outline| &outline.polyline));
    let (framed_bodies, framed_holes) = (bodies.iter().map(|ring| scaling.indexed(ring)).collect_vec(), holes.iter().map(|ring| scaling.indexed(ring)).collect_vec());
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
        let framed = scaling.indexed(&cell);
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
                let (inside, _) = clip(slice::from_ref(framed.as_ref()), &framed_bodies[body], BooleanOp::And);
                carving.get(&body).into_iter().flatten().fold((inside, Vec::new()), |(pieces, mut carved), hole| {
                    let (kept, cut) = clip(&pieces, hole, BooleanOp::Not);
                    carved.extend(cut);
                    (kept, carved)
                })
            })
            .unzip();
        resulting(kept.iter().flatten().map(|piece| restored.vertices(&piece.polyline)), carved.iter().flatten().map(|hole| restored.vertices(hole)), tolerance)
    };
    let mut claimed = FixedBitSet::with_capacity(triangulation.num_vertices());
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
    sites
        .into_iter()
        .map(|site| match (rectangle, triangulation.locate_vertex(site)) {
            (_, Some(vertex)) if vertex.out_edge().is_none() && !claimed.put(vertex.index()) => Ok(boundary.clone()),
            (Some(corners), Some(vertex)) if !claimed.put(vertex.index()) => {
                cell.clear();
                cell.extend(corners);
                vertex.out_edges().for_each(|edge| bisected(site, edge.to().position(), &mut cell, &mut scratch));
                surviving::<{ Closure::Closed }>(cell.iter().map(|corner| PlineVertex::new(corner.x, corner.y, 0.0)), tolerance)?.map_or_else(|| Ok(Region::empty()), clipped)
            }
            _ => Ok(Region::empty()),
        })
        .collect()
}

fn prepare_sites<T>(sites: impl IntoIterator<Item: Borrow<Point2<f64>>>, mut insert: impl FnMut(spade::Point2<f64>) -> Result<T, InsertionError>) -> Result<Vec<T>, PlanarError> {
    sites
        .into_iter()
        .enumerate()
        .map(|(site, point)| insert(position(*point.borrow())).map_err(|source| (site, source)))
        .collect::<Validated<_, _>>()
        .ok()
        .map_err(|sites| PlanarError::Insertion { sites })
}

fn position(point: impl Into<[f64; 2]>) -> spade::Point2<f64> { spade::mitigate_underflow(point.into().into()) }
