use core::borrow::Borrow;
use core::iter;

use cavalier_contours::shape_algorithms::Shape;
use fixedbitset::FixedBitSet;
use itertools::Itertools;
use nalgebra::Point2;
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use spade::handles::{FixedFaceHandle, FixedVertexHandle, InnerTag};
use spade::{ConstrainedDelaunayTriangulation, RefinementParameters, RefinementResult, Triangulation as _};
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use crate::{PlanarError, Region, flattened, position};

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
        let vertices = loops.into_iter().flatten().map(position).collect();
        let loaded = ConstrainedDelaunayTriangulation::<spade::Point2<f64>>::try_bulk_load_cdt(vertices, edges, |edge| crossing.push(edge)).map_err(|source| PlanarError::Extent { source })?;
        let mut cdt = crossing
            .into_iter()
            .map(|edge| edge.map(|index| point(loaded.vertex(FixedVertexHandle::from_index(index)).position())))
            .try_into_nonempty_iter()
            .map(NonEmptyIterator::collect::<NEVec<_>>)
            .map_or(Ok(loaded), |segments| Err(PlanarError::Crossing { segments }))?;
        let sites = sites
            .into_iter()
            .enumerate()
            .map(|(site, location)| cdt.insert(position(*location.borrow())).map_err(|source| (site, source)))
            .collect::<Validated<Vec<_>, _>>()
            .ok()
            .map_err(|sites| PlanarError::Insertion { sites })?;
        let (parameters, unrefined) = refinement.map_or_else(|| (RefinementParameters::new().with_max_additional_vertices(0), true), |parameters| (parameters, false));
        let RefinementResult { excluded_faces, refinement_complete } = cdt.refine(parameters.exclude_outer_faces(true));
        let excluded = excluded_faces.iter().map(FixedFaceHandle::<InnerTag>::index).collect::<FixedBitSet>();
        let kept = cdt.inner_faces().filter(|face| !excluded.contains(face.fix().index())).map(|face| face.vertices().map(|vertex| vertex.fix().index())).collect_vec();
        let used = kept.iter().flatten().copied().collect::<FixedBitSet>();
        let slots = (0..cdt.num_vertices())
            .scan(0_usize, |next, vertex| {
                let slot = *next;
                *next += usize::from(used.contains(vertex));
                Some(slot)
            })
            .collect_vec();
        Ok(Self {
            vertices: cdt.vertices().filter(|vertex| used.contains(vertex.fix().index())).map(|vertex| point(vertex.position())).collect(),
            triangles: kept.into_iter().map(|corners| corners.map(|vertex| slots[vertex])).collect(),
            sites: sites.into_iter().map(|vertex| used.contains(vertex.index()).then_some(slots[vertex.index()])).collect(),
            refinement_complete: unrefined || refinement_complete,
        })
    }
}
