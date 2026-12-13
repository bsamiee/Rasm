use core::cell::Cell;
use core::f64::consts::FRAC_1_SQRT_2;
use core::iter;

use itertools::Itertools as _;
use kurbo::{BezPath, Line, ParamCurve as _, ParamCurveNearest as _, PathSeg, Point, Shape as _};
use linesweeper::FillRule;
use nalgebra::{Point3, Unit, UnitVector3};
use nonempty_collections::NEVec;
use rasm_drawing::{Region, Visibility};
use rasm_mesh::Source;
use rasm_proximity::rays::{self, Hit};
use rayon::iter::{IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use spade::handles::{DirectedEdgeHandle, FixedVertexHandle};
use spade::{CdtEdge, ConstrainedDelaunayTriangulation, HierarchyHintGenerator, Intersection, LineIntersectionIterator, Point2, Triangulation as _, mitigate_underflow};
use typed_floats::InvalidNumber;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use validated::Validated;

use crate::visibility::{Lines, Piece, window};
use crate::{Frame, Operation, Prepared, Scene, View, ViewsError, ray};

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

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn faces(view: &View) -> Result<Vec<Face>, NEVec<ViewsError>> { visible(&view.frame, &view.scene, &view.lines, view.tolerance).map(|faces| faces.into_iter().map(|(face, _)| face).collect()) }

pub(crate) fn visible(frame: &Frame, scene: &Scene, lines: &Lines, tolerance: StrictlyPositiveFinite) -> Result<Vec<(Face, Point3<f64>)>, NEVec<ViewsError>> {
    fn bounding(edge: DirectedEdgeHandle<'_, Point2<f64>, Cell<bool>, CdtEdge<()>, Option<Sample>>) -> bool {
        let owner = |side: DirectedEdgeHandle<'_, Point2<f64>, Cell<bool>, CdtEdge<()>, Option<Sample>>| side.face().data().map(|Sample { key, .. }| key);
        owner(edge) != owner(edge.rev())
    }
    fn after(edge: DirectedEdgeHandle<'_, Point2<f64>, Cell<bool>, CdtEdge<()>, Option<Sample>>) -> Option<DirectedEdgeHandle<'_, Point2<f64>, Cell<bool>, CdtEdge<()>, Option<Sample>>> {
        iter::successors(Some(edge.next()), |turn| Some(turn.rev().next())).find(|&turn| bounding(turn)).filter(|next| !next.data().replace(true))
    }
    #[stacksafe::stacksafe]
    fn constrain(
        triangulation: &mut ConstrainedDelaunayTriangulation<Point2<f64>, Cell<bool>, (), Option<Sample>, HierarchyHintGenerator<f64>>,
        [from, to]: [FixedVertexHandle; 2],
        snapped: &impl Fn(Point) -> Point2<f64>,
        reach: f64,
    ) -> Result<(), ViewsError> {
        match triangulation
            .try_add_constraint(from, to)
            .is_empty()
            .then(|| {
                LineIntersectionIterator::new_from_handles(triangulation, from, to).find_map(|intersection| match intersection {
                    Intersection::EdgeIntersection(edge) if edge.is_constraint_edge() => {
                        let [sight, wall] = [[from, to].map(|vertex| triangulation.vertex(vertex).position()), edge.positions()].map(|[head, tail]| Line::new((head.x, head.y), (tail.x, tail.y)));
                        let length = sight.length();
                        iter::chain(sight.crossing_point(wall).map(|crossing| wall.eval(wall.nearest(crossing, 0.0).t)), [wall.p0, wall.p1])
                            .map(snapped)
                            .find(|&Point2 { x, y }| {
                                let node = Point::new(x, y);
                                sight.nearest(node, 0.0).distance_sq <= reach.powi(2) && node.distance(sight.p0) < length && node.distance(sight.p1) < length
                            })
                            .map(|node| (node, edge.from().fix()))
                    }
                    Intersection::EdgeIntersection(_) | Intersection::VertexIntersection(_) | Intersection::EdgeOverlap(_) => None,
                })
            })
            .flatten()
        {
            None => Ok(()),
            Some((crossing, hint)) => {
                let node = triangulation.insert_with_hint(crossing, hint)?;
                [[node, to], [from, node]].into_iter().filter(|_| from != node && node != to).try_for_each(|ends| constrain(triangulation, ends, snapped, reach))
            }
        }
    }
    let reach = tolerance.get();
    let corners = window(frame);
    let pitch = reach * FRAC_1_SQRT_2;
    let snapped = |point: Point| mitigate_underflow(Point2::new((point.x / pitch).round() * pitch, (point.y / pitch).round() * pitch));
    let mut triangulation = ConstrainedDelaunayTriangulation::<Point2<f64>, Cell<bool>, (), Option<Sample>, HierarchyHintGenerator<f64>>::new();
    let handles = Iterator::try_collect::<Vec<_>>(&mut iter::chain(&lines.vertices, &corners).map(|&point| triangulation.insert(snapped(point)))).map_err(ViewsError::from)?;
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
        .try_for_each(|ends| constrain(&mut triangulation, ends, &snapped, reach))?;
    let normalized = frame.picture.inverse();
    let (cells, casts): (Vec<_>, Vec<_>) = triangulation
        .inner_faces()
        .filter_map(|face| {
            let Point2 { x, y } = face.center();
            let (near, segment) = ray(frame, normalized * Point::new(x, y));
            match Unit::try_new_and_get(segment, 0.0).map(|(direction, length)| (direction, PositiveFinite::new(length + reach))) {
                Some((direction, Ok(distance))) => Some((face.fix(), (near - direction.scale(reach), direction, ..distance))),
                None | Some((_, Err(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite))) => None,
            }
        })
        .unzip();
    let surface = |hit: &Hit| scene.bodies[hit.element].surface;
    let exact = || rays::crossings(&scene.assembly, casts.par_iter().map(|&(start, direction, distance)| (start, direction, tolerance.into()..distance.end)));
    let tolerant = || rays::crossings(&scene.assembly, casts.par_iter().copied());
    let crossed = match (scene.bodies.iter().any(|body| body.surface), scene.bodies.iter().any(|body| !body.surface)) {
        (true, true) => {
            let surfaces = exact().map_err(ViewsError::from)?;
            let solids = tolerant().map_err(ViewsError::from)?;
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
        (true, false) => exact().map_err(ViewsError::from)?,
        (false, _) => tolerant().map_err(ViewsError::from)?,
    };
    let owner = |hit: &Hit| {
        let Prepared { body, sources, .. } = &scene.bodies[hit.element];
        sources[hit.subshape.strict_cast::<usize>()].map(|source| (*body, source))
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
            let ring = iter::successors(Some(seed), |&edge| after(edge))
                .map(|edge| {
                    let Point2 { x, y } = edge.from().position();
                    Point::new(x, y)
                })
                .collect::<Vec<_>>();
            (key, ((point, normal), BezPath::from_path_segments(ring.into_iter().circular_array_windows().map(|[from, to]| PathSeg::Line(Line::new(from, to))))))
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
                .map_err(|refusal| ViewsError::Linework { operation: Operation::Region(body), source: refusal })
                .transpose()
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()
}
