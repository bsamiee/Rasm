use core::cell::Cell;
use core::f64::consts::FRAC_1_SQRT_2;
use core::iter;
use core::ops::ControlFlow;
use std::collections::HashSet;

use itertools::Itertools as _;
use kurbo::{BezPath, PathEl, Point, Shape as _};
use linesweeper::FillRule;
use nalgebra::{Point3, Unit, UnitVector3};
use nonempty_collections::NEVec;
use rasm_mesh::Source;
use rasm_proximity::rays::{self, Hit};
use rayon::iter::{FromParallelIterator, IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use smallvec::SmallVec;
use spade::handles::DirectedEdgeHandle;
use spade::{CdtEdge, ConstrainedDelaunayTriangulation, HasPosition, HierarchyHintGenerator, Point2, Triangulation as _, mitigate_underflow};
use typed_floats::InvalidNumber;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use validated::Validated;

use super::visibility::{Lines, Piece};
use super::{Frame, Prepared, Scene, ViewError};
use crate::Visibility;
use crate::regions::Region;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Face {
    pub body: usize,
    pub source: Source,
    pub normal: UnitVector3<f64>,
    pub region: Region,
}

#[derive(Debug, Clone, Copy)]
struct Sample {
    key: (usize, Source, Option<u32>),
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

pub(super) fn visible<T, C>(
    frame: &Frame,
    scene: &Scene,
    lines: &Lines,
    seams: &HashSet<(usize, Source)>,
    tolerance: StrictlyPositiveFinite,
    emit: impl Fn(Face, Point3<f64>, Option<u32>) -> T + Sync,
) -> Result<C, NEVec<ViewError>>
where
    T: Send,
    C: FromParallelIterator<T>,
{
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
    (0..corners.len())
        .rev()
        .map(|index| [first + index, first + (index + 1) % corners.len()])
        .chain(lines.pieces.iter().rev().filter(|piece| piece.visibility == Visibility::Visible).map(|&Piece { ends, .. }| ends))
        .map(|ends| ends.map(|index| handles[index]))
        .filter(|[from, to]| from != to)
        .for_each(|[from, to]| {
            triangulation.add_constraint_and_split(from, to, |grid| Node { grid, point: Point::new(grid.x, grid.y) });
        });

    let intervals = |length| Ok((PositiveFinite::new(length)?, PositiveFinite::new(length + reach)?));
    let casts = triangulation
        .inner_faces()
        .filter_map(|face| {
            let Point2 { x, y } = face.center();
            let (near, segment) = frame.ray(Point::new(x, y));
            let (direction, length) = Unit::try_new_and_get(segment, 0.0)?;
            match intervals(length) {
                Ok((exact, extended)) => Some((face.fix(), (near, direction, exact, extended))),
                Err(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite) => None,
            }
        })
        .collect::<Vec<_>>();
    let owner = |hit: &Hit| {
        let prepared = &scene.bodies[hit.element];
        scene.facet(seams, hit.element, hit.subshape).map(|(source, facet)| (prepared.body, source, facet))
    };
    let identity = || (f64::INFINITY, SmallVec::<[Hit; 1]>::new());
    let collect = |(nearest, mut hits): (f64, SmallVec<[Hit; 1]>), hit: Hit| {
        let next = nearest.min(hit.time_of_impact);
        hits.retain(|candidate| candidate.time_of_impact <= next + reach);
        hits.extend((hit.time_of_impact <= next + reach).then_some(hit));
        ControlFlow::Continue((next, hits))
    };
    let cast = |clearance: Option<StrictlyPositiveFinite>| {
        let accepts = |body: &Prepared| body.sources.is_some() == clearance.is_some();
        let offset = clearance.map_or_default(f64::from);
        let rays = casts.par_iter().map(|&(_, (start, direction, exact, extended))| match clearance {
            None => (start, direction, ..=exact),
            Some(_) => (start - direction.scale(offset), direction, ..=extended),
        });
        let reduce = |state, hit: Hit| match &scene.bodies[hit.element] {
            body if accepts(body) => collect(state, Hit { time_of_impact: hit.time_of_impact - offset, ..hit }),
            _ => ControlFlow::Continue(state),
        };
        scene.bodies.iter().any(accepts).then(|| rays::reduce_crossings(&scene.assembly, rays, identity, reduce)).transpose().map_err(ViewError::from)
    };
    let exact = cast(None)?;
    let tolerant = cast(Some(tolerance))?;

    let samples = |index: usize| {
        let [exact, tolerant] = [&exact, &tolerant].map(|outcomes| outcomes.as_ref().map(|outcomes| &outcomes[index]));
        let nearest = iter::chain(exact, tolerant).map(|&(nearest, _)| nearest).reduce(f64::min)?;
        let hit = iter::chain(exact, tolerant)
            .flat_map(|(_, hits)| hits)
            .filter(|hit| hit.time_of_impact <= nearest + reach)
            .min_by(|left, right| owner(left).cmp(&owner(right)).then(left.time_of_impact.total_cmp(&right.time_of_impact)).then(left.element.cmp(&right.element)))?;
        owner(hit).zip(Unit::try_new(hit.normal, 0.0)).map(|(key, normal)| Sample { key, point: hit.point, normal })
    };
    casts.into_iter().enumerate().for_each(|(index, (cell, _))| *triangulation.face_data_mut(cell) = samples(index));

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
        .into_grouping_map()
        .reduce(|(sample, mut outline), _, (_, ring)| {
            outline.extend(ring.into_elements());
            (sample, outline)
        })
        .into_iter()
        .sorted_unstable_by_key(|&(key, _)| key)
        .collect::<Vec<_>>()
        .into_par_iter()
        .filter_map(|((body, source, facet), ((point, normal), outline))| {
            Region::new(outline, FillRule::NonZero, tolerance)
                .map(|region| (!region.contours.is_empty()).then(|| emit(Face { body, source, normal, region }, point, facet)))
                .map_err(|refusal| ViewError::Region { body, source: refusal })
                .transpose()
        })
        .collect::<Validated<C, _>>()
        .ok()
}
