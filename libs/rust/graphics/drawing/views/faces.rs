use core::cell::Cell;
use core::f64::consts::FRAC_1_SQRT_2;
use core::iter;

use itertools::Itertools as _;
use kurbo::{BezPath, PathEl, Point, Shape as _};
use linesweeper::FillRule;
use nalgebra::{Point3, Unit, UnitVector3};
use nonempty_collections::NEVec;
use rasm_mesh::Source;
use rasm_proximity::rays::{self, Hit};
use rayon::iter::{IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use spade::handles::DirectedEdgeHandle;
use spade::{CdtEdge, ConstrainedDelaunayTriangulation, HasPosition, HierarchyHintGenerator, Point2, Triangulation as _, mitigate_underflow};
use typed_floats::InvalidNumber;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use validated::Validated;

use super::visibility::{Lines, Piece};
use super::{Frame, Scene, ViewError};
use crate::Visibility;
use crate::regions::Region;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Face {
    pub body: usize,
    pub source: Source,
    pub normal: UnitVector3<f64>,
    pub region: Region,
}

#[derive(Debug, Clone, Copy)]
struct Sample {
    key: (usize, Source),
    point: Point3<f64>,
    normal: UnitVector3<f64>,
}

#[derive(Debug, Clone, Copy)]
struct Node {
    grid: Point2<f64>,
    point: Point,
}

impl HasPosition for Node {
    type Scalar = f64;

    fn position(&self) -> Point2<f64> { self.grid }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn visible(frame: &Frame, scene: &Scene, lines: &Lines, tolerance: StrictlyPositiveFinite) -> Result<Vec<(Face, Point3<f64>)>, NEVec<ViewError>> {
    fn bounding(edge: DirectedEdgeHandle<'_, Node, Cell<bool>, CdtEdge<()>, Option<Sample>>) -> bool {
        let owner = |side: DirectedEdgeHandle<'_, Node, Cell<bool>, CdtEdge<()>, Option<Sample>>| side.face().data().map(|Sample { key, .. }| key);
        owner(edge) != owner(edge.rev())
    }
    fn after(edge: DirectedEdgeHandle<'_, Node, Cell<bool>, CdtEdge<()>, Option<Sample>>) -> Option<DirectedEdgeHandle<'_, Node, Cell<bool>, CdtEdge<()>, Option<Sample>>> {
        iter::successors(Some(edge.next()), |turn| Some(turn.rev().next())).find(|&turn| bounding(turn)).filter(|next| !next.data().replace(true))
    }
    let reach = tolerance.get();
    let corners = frame.corners();
    let pitch = reach * FRAC_1_SQRT_2;
    let snapped = |point: Point| Node { grid: mitigate_underflow(Point2::new((point.x / pitch).round() * pitch, (point.y / pitch).round() * pitch)), point };
    let mut triangulation = ConstrainedDelaunayTriangulation::<Node, Cell<bool>, (), Option<Sample>, HierarchyHintGenerator<f64>>::new();
    let handles = iter::chain(&lines.vertices, &corners).map(|&point| triangulation.insert(snapped(point))).collect::<Result<Vec<_>, _>>().map_err(ViewError::from)?;
    let first = handles.len() - corners.len();
    lines
        .pieces
        .iter()
        .filter(|piece| piece.visibility == Visibility::Visible)
        .map(|&Piece { ends, .. }| ends)
        .chain((first..first + corners.len()).circular_array_windows())
        .map(|[from, to]| [handles[from], handles[to]])
        .filter(|[from, to]| from != to)
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .for_each(|[from, to]| {
            triangulation.add_constraint_and_split(from, to, |grid| Node { grid, point: Point::new(grid.x, grid.y) });
        });
    let normalized = frame.picture.inverse();
    let (cells, casts): (Vec<_>, Vec<_>) = triangulation
        .inner_faces()
        .filter_map(|face| {
            let Point2 { x, y } = face.center();
            let (near, segment) = frame.ray(normalized * Point::new(x, y));
            let (direction, length) = Unit::try_new_and_get(segment, 0.0)?;
            match PositiveFinite::new(length + reach) {
                Ok(distance) => Some((face.fix(), (near - direction.scale(reach), direction, ..distance))),
                Err(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite) => None,
            }
        })
        .unzip();
    let surface = |hit: &Hit| scene.bodies[hit.element].sources.is_none();
    let exact = || rays::crossings(&scene.assembly, casts.par_iter().map(|&(start, direction, distance)| (start, direction, tolerance.into()..distance.end)));
    let tolerant = || rays::crossings(&scene.assembly, casts.par_iter().copied());
    let crossed = match (scene.bodies.iter().any(|body| body.sources.is_none()), scene.bodies.iter().any(|body| body.sources.is_some())) {
        (true, true) => {
            let surfaces = exact().map_err(ViewError::from)?;
            let solids = tolerant().map_err(ViewError::from)?;
            iter::zip(surfaces, solids)
                .map(|(surfaces, solids)| {
                    surfaces
                        .into_iter()
                        .filter(surface)
                        .merge_by(solids.into_iter().filter(|hit| !surface(hit)), |left, right| left.time_of_impact.total_cmp(&right.time_of_impact).then(left.element.cmp(&right.element)).is_le())
                        .collect()
                })
                .collect()
        }
        (true, false) => exact().map_err(ViewError::from)?,
        (false, _) => tolerant().map_err(ViewError::from)?,
    };
    let owner = |hit: &Hit| {
        let prepared = &scene.bodies[hit.element];
        prepared.source(hit.subshape).map(|source| (prepared.body, source))
    };
    let front = |hits: &[Hit]| {
        let nearest = hits.first()?.time_of_impact;
        let hit = hits.iter().take_while(|hit| hit.time_of_impact <= nearest + reach).min_by_key(|hit| owner(hit))?;
        owner(hit).zip(Unit::try_new(hit.normal, 0.0)).map(|(key, normal)| Sample { key, point: hit.point, normal })
    };
    iter::zip(cells, crossed).for_each(|(cell, hits)| *triangulation.face_data_mut(cell) = front(&hits));
    triangulation
        .directed_edges()
        .filter(|&seed| bounding(seed))
        .filter_map(|seed| seed.face().data().filter(|_| !seed.data().replace(true)).map(|sample| (seed, sample)))
        .map(|(seed, Sample { key, point, normal })| {
            let outline = iter::once(PathEl::MoveTo(seed.from().data().point))
                .chain(iter::successors(after(seed), |&edge| after(edge)).map(|edge| PathEl::LineTo(edge.from().data().point)))
                .chain([PathEl::ClosePath])
                .collect::<BezPath>();
            (key, ((point, normal), outline))
        })
        .filter(|(_, (_, outline))| 2.0 * outline.area().abs() > reach * outline.perimeter(reach))
        .into_group_map()
        .into_iter()
        .filter_map(|(key, members)| {
            members.first().map(|&(sample, _)| sample).map(|sample| (key, (sample, members.into_iter().flat_map(|(_, outline)| outline.into_elements()).collect::<BezPath>())))
        })
        .sorted_unstable_by_key(|&(key, _)| key)
        .collect::<Vec<_>>()
        .into_par_iter()
        .filter_map(|((body, source), ((point, normal), outline))| {
            Region::new(outline, FillRule::NonZero, tolerance)
                .map(|region| (!region.contours.is_empty()).then_some((Face { body, source, normal, region }, point)))
                .map_err(|refusal| ViewError::Region { body, source: refusal })
                .transpose()
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
}
