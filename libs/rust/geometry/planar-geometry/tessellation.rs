use core::borrow::Borrow;
use core::cell::LazyCell;
use core::{convert, iter, mem};
use std::collections::VecDeque;

use cavalier_contours::polyline::{self, BooleanOp, BooleanResult, BooleanResultPline, PlineSource as _, PlineVertex};
use cavalier_contours::shape_algorithms::Shape;
use fixedbitset::FixedBitSet;
use itertools::{Either, Itertools as _};
use nalgebra::Point2;
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use spade::handles::FixedVertexHandle;
use spade::{ConstrainedDelaunayTriangulation, DelaunayTriangulation, HasPosition, InsertionError, RefinementParameters, RefinementResult, Triangulation as _};
use static_aabb2d_index::AABB;
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use crate::paths::{Closure, collapsed, flattened, normalized, spatially_indexed};
use crate::regions::{Scaling, boolean, resulting};
use crate::{Defect, PlanarError, Region};

// --- [TYPES] ---------------------------------------------------------------------------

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

        let excluded = excluded_faces.into_iter().map(|face| face.index()).collect::<FixedBitSet>();
        let mut used = FixedBitSet::with_capacity(cdt.num_vertices());
        let mut triangles = cdt
            .inner_faces()
            .filter(|face| !excluded.contains(face.fix().index()))
            .map(|face| {
                let vertices = face.vertices().map(|vertex| vertex.fix().index());
                used.extend(vertices);
                vertices
            })
            .collect_vec();
        let mut slots = vec![0; cdt.num_vertices()];
        let vertices = used
            .ones()
            .enumerate()
            .map(|(slot, index)| {
                slots[index] = slot;
                point(cdt.vertex(FixedVertexHandle::from_index(index)).position())
            })
            .collect();
        triangles.iter_mut().for_each(|triangle| *triangle = triangle.map(|vertex| slots[vertex]));
        Ok(Self {
            vertices,
            triangles: triangles.into_boxed_slice(),
            sites: sites.into_iter().map(|vertex| used.contains(vertex.index()).then_some(slots[vertex.index()])).collect(),
            refinement_complete: unrefined || refinement_complete,
        })
    }
}

#[derive(Debug, Clone)]
struct Site {
    index: usize,
    point: spade::Point2<f64>,
}

impl HasPosition for Site {
    type Scalar = f64;

    fn position(&self) -> spade::Point2<f64> { self.point }
}

#[derive(Debug, Clone)]
pub struct Voronoi {
    sites: DelaunayTriangulation<Site>,
    site_count: usize,
}

impl Voronoi {
    pub fn new<I>(sites: I) -> Result<Self, PlanarError>
    where I: IntoIterator<Item: Borrow<Point2<f64>>> {
        let sites = prepare_sites(sites, |index, point| spade::validate_vertex(&point).map(|()| Site { index, point }))?;
        let site_count = sites.len();
        let sites = DelaunayTriangulation::<Site>::bulk_load_stable(sites).map_err(|source| PlanarError::Extent { source })?;
        Ok(Self { sites, site_count })
    }

    pub fn clip(&self, boundary: &Region, tolerance: StrictlyPositiveFinite) -> Result<Vec<Region>, PlanarError> {
        let Shape { ccw_plines: bodies, plines_index, .. } = &boundary.shape;
        let mut regions = iter::repeat_with(Region::empty).take(self.site_count).collect_vec();
        let domains = plines_index.bounds().map(|AABB { min_x, min_y, max_x, max_y }| [[min_x, min_y], [max_x, min_y], [max_x, max_y], [min_x, max_y]].map(Point2::from));
        let scaling = LazyCell::new(|| Scaling::of(boundary.outlines().map(|outline| &outline.polyline)));
        let rings = LazyCell::new(|| {
            let frame = *scaling;
            boundary.outlines().map(|ring| LazyCell::new(move || frame.indexed(ring))).collect_vec()
        });
        let (mut polygon, mut scratch, mut stack) = (Vec::new(), Vec::new(), Vec::new());

        let mut intersect = |outline: polyline::Polyline<f64>, AABB { min_x, min_y, max_x, max_y }: AABB<f64>| {
            let outline = scaling.outline(&outline);
            let (near, holes): (Vec<_>, Vec<_>) = plines_index
                .query_iter_with_stack(min_x, min_y, max_x, max_y, &mut stack)
                .partition_map(|ring| ring.checked_sub(bodies.len()).map_or(Either::Left(ring), |hole| Either::Right((boundary.owners[hole], ring))));
            let holes = holes.into_iter().into_group_map();
            let reach = scaling.length(tolerance.get());
            let (kept, carved): (Vec<_>, Vec<_>) = near
                .into_iter()
                .flat_map(|body| {
                    let inside = boolean(&rings[body], &outline, BooleanOp::And, reach).pos_plines;
                    subtract_holes(inside, holes.get(&body).into_iter().flatten().map(|&hole| &rings[hole].polyline), reach)
                })
                .partition_map(convert::identity);
            let restored = scaling.inverse();
            resulting(kept.iter().map(|piece| restored.vertices(piece)), carved.iter().map(|piece| restored.vertices(piece)), tolerance)
        };

        domains.into_iter().flat_map(|corners| iter::zip(self.sites.vertices(), iter::repeat(corners))).try_for_each(|(vertex, corners)| {
            let region = match vertex.out_edge() {
                None => Ok(boundary.clone()),
                Some(_) => {
                    polygon.clear();
                    polygon.extend(corners);
                    let neighbors = vertex.out_edges().map(|edge| edge.to().position());
                    bounded_cell(vertex.position(), neighbors, &mut polygon, &mut scratch, tolerance)?.map_or_else(|| Ok(Region::empty()), |(outline, bounds)| intersect(outline, bounds))
                }
            }?;
            regions[vertex.data().index] = region;
            Ok::<(), PlanarError>(())
        })?;
        Ok(regions)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

fn bounded_cell(
    site: spade::Point2<f64>,
    neighbors: impl Iterator<Item = spade::Point2<f64>>,
    polygon: &mut Vec<Point2<f64>>,
    buffer: &mut Vec<Point2<f64>>,
    tolerance: StrictlyPositiveFinite,
) -> Result<Option<(polyline::Polyline<f64>, AABB<f64>)>, PlanarError> {
    neighbors.for_each(|other| {
        let middle = Point2::new(site.x.midpoint(other.x), site.y.midpoint(other.y));
        let axis = Point2::new(other.x, other.y) - Point2::new(site.x, site.y);
        let normal = axis / axis.amax();
        let pairs = polygon.iter().copied().map(|point| (point, normal.dot(&(point - middle)))).circular_array_windows();
        buffer.clear();
        buffer.extend(
            pairs.flat_map(|[(from, start), (to, end)]| {
                iter::chain(((start < 0.0 && end > 0.0) || (end < 0.0 && start > 0.0)).then(|| from.lerp(&to, start / (start - end))), (end <= 0.0).then_some(to))
            }),
        );
        mem::swap(polygon, buffer);
    });
    match normalized::<{ Closure::Closed }>(polygon.iter().map(|corner| PlineVertex::new(corner.x, corner.y, 0.0)), tolerance) {
        Ok(outline) => {
            let scaling = Scaling::of([&outline]);
            let extent = outline.extents().filter(|_| !collapsed(&scaling.outline(&outline), scaling.length(tolerance.get())));
            Ok(extent.map(|bounds| (outline, bounds)))
        }
        Err(Defect::Collapsed) => Ok(None),
        Err(defect @ (Defect::NonFinite { .. } | Defect::SelfIntersecting { .. } | Defect::Unenclosed | Defect::Overlapping)) => Err(PlanarError::Invalid { defect }),
    }
}

fn subtract_holes<'ring>(
    pieces: Vec<BooleanResultPline<polyline::Polyline<f64>>>,
    holes: impl Iterator<Item = &'ring polyline::Polyline<f64>>,
    reach: f64,
) -> impl Iterator<Item = Either<polyline::Polyline<f64>, polyline::Polyline<f64>>> {
    let (kept, _, carved) = holes.fold((VecDeque::from(pieces), VecDeque::new(), Vec::new()), |(mut kept, mut scratch, mut carved), hole| {
        scratch.extend(iter::from_fn(|| kept.pop_front()).flat_map(|piece| {
            let BooleanResult { pos_plines, neg_plines, .. } = boolean(&spatially_indexed(piece.pline), hole, BooleanOp::Not, reach);
            carved.extend(neg_plines.into_iter().map(|cutout| cutout.pline));
            pos_plines
        }));
        (scratch, kept, carved)
    });
    iter::chain(carved.into_iter().map(Either::Right), kept.into_iter().map(|piece| Either::Left(piece.pline)))
}
