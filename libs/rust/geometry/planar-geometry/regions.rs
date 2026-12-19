use core::borrow::Borrow;
use core::cell::LazyCell;
use core::cmp::Ordering;
use core::{convert, iter};
use std::borrow::Cow;

use cavalier_contours::core::math::Vector2;
use cavalier_contours::polyline::{self, BooleanOp, BooleanResult, PlineBooleanOptions, PlineContainsOptions, PlineContainsResult, PlineOrientation, PlineSource, PlineSourceMut as _, PlineVertex};
use cavalier_contours::shape_algorithms::{IndexedPolyline, Shape};
use either::Either;
use fixedbitset::FixedBitSet;
use geo_types::{LineString, MultiPolygon, Polygon};
use itertools::Itertools as _;
use nalgebra::{Point2, Reflection2, Similarity2};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::paths::{Closure, Polyline, checked, collapsed, flattened, measured, placed, segment, straight};
use crate::{Defect, PlanarError};

#[derive(Debug, Clone)]
pub struct Region {
    pub(crate) mut(self) shape: Shape<f64>,
    pub(crate) mut(self) owners: Vec<usize>,
}

impl Region {
    pub(crate) fn empty() -> Self { Self { shape: Shape::empty(), owners: Vec::new() } }

    pub fn new<I, H>(polygons: I, tolerance: StrictlyPositiveFinite) -> Result<Self, PlanarError>
    where
        I: IntoIterator<Item = (Polyline<{ Closure::Closed }>, H)>,
        H: IntoIterator<Item = Polyline<{ Closure::Closed }>>,
    {
        nested(polygons.into_iter().map(|(exterior, holes)| iter::once(exterior).chain(holes).map(|ring| Ok(ring.outline))).enumerate(), tolerance)
    }

    pub fn from_polygons<I>(polygons: I, tolerance: StrictlyPositiveFinite) -> Result<Self, PlanarError>
    where I: IntoIterator<Item: Borrow<Polygon<f64>>> {
        nested(
            polygons.into_iter().enumerate().filter(|(_, polygon)| !(polygon.borrow().exterior().0.is_empty() && polygon.borrow().interiors().is_empty())).map(|(index, polygon)| {
                let rings = polygon.borrow();
                (index, iter::once(rings.exterior()).chain(rings.interiors()).map(|ring| checked::<{ Closure::Closed }>(straight(ring), tolerance)).collect_vec())
            }),
            tolerance,
        )
    }

    #[must_use]
    pub fn polygons(&self) -> Vec<(Polyline<{ Closure::Closed }>, Vec<Polyline<{ Closure::Closed }>>)> {
        rings(self).map(|(body, holes)| (measured(body.clone()), holes.into_iter().map(|hole| measured(hole.clone())).collect())).collect()
    }

    #[must_use]
    pub fn area(&self) -> f64 { iter::chain(&self.shape.ccw_plines, &self.shape.cw_plines).map(|ring| ring.polyline.area()).sum() }

    pub fn to_multi_polygon(&self, tolerance: StrictlyPositiveFinite) -> Result<MultiPolygon<f64>, PlanarError> {
        let line = |outline: &IndexedPolyline<f64>| flattened(&outline.polyline, tolerance).map(Iterator::collect::<LineString<_>>);
        rings(self)
            .map(|(body, holes)| line(body).and_then(|exterior| holes.into_iter().map(line).collect::<Result<Vec<_>, _>>().map(|interiors| Polygon::new(exterior, interiors))))
            .collect::<Result<Vec<_>, _>>()
            .map(MultiPolygon::new)
    }

    pub fn transformed(&self, placement: &Similarity2<f64>, mirror: Option<&Reflection2<f64>>, tolerance: StrictlyPositiveFinite) -> Result<Self, PlanarError> {
        let Shape { ccw_plines: bodies, cw_plines: holes, .. } = &self.shape;
        resulting(bodies.iter().map(|body| placed(&body.polyline, placement, mirror)), holes.iter().map(|hole| placed(&hole.polyline, placement, mirror)), tolerance)
    }

    #[must_use]
    pub fn winding_number(&self, point: Point2<f64>, tolerance: StrictlyPositiveFinite) -> Option<i32> {
        (point.x.is_finite() && point.y.is_finite()).then_some(())?;
        let (at, reach) = (Vector2::new(point.x, point.y), tolerance.get());
        let [min_x, min_y, max_x, max_y] = [point.x - reach, point.y - reach, point.x + reach, point.y + reach];
        self.shape
            .plines_index
            .query_iter(min_x, min_y, max_x, max_y)
            .map(|index| boundary(&self.shape, index))
            .map(|IndexedPolyline { polyline: outline, spatial_index }| {
                spatial_index
                    .query_iter(min_x, min_y, max_x, max_y)
                    .all(|index| {
                        let (start, end) = segment(outline, index);
                        polyline::seg_distance_is_greater_than(start, end, at, reach, reach)
                    })
                    .then(|| outline.winding_number(at))
            })
            .sum()
    }

    pub fn boolean(left: &Polyline<{ Closure::Closed }>, right: &Polyline<{ Closure::Closed }>, operation: BooleanOp, tolerance: StrictlyPositiveFinite) -> Result<Self, PlanarError> {
        let scaling = Scaling::of([&left.outline.polyline, &right.outline.polyline]);
        let first = scaling.indexed(&left.outline);
        let IndexedPolyline { polyline: first, spatial_index } = first.as_ref();
        let BooleanResult { pos_plines: bodies, neg_plines: holes, .. } = first.boolean_opt(&scaling.outline(&right.outline.polyline), operation, &PlineBooleanOptions {
            pline1_aabb_index: Some(spatial_index),
            pos_equal_eps: scaling.length(tolerance.get()),
            collapsed_area_eps: None,
        });
        let restored = scaling.inverse();
        resulting(bodies.iter().map(|body| restored.vertices(&body.pline)), holes.iter().map(|hole| restored.vertices(&hole.pline)), tolerance)
    }
}

impl From<Polyline<{ Closure::Closed }>> for Region {
    fn from(value: Polyline<{ Closure::Closed }>) -> Self { Self { shape: oriented([value.outline], iter::empty()), owners: Vec::new() } }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct Scaling(f64);

impl Scaling {
    pub(crate) fn of<'outline>(outlines: impl IntoIterator<Item = &'outline polyline::Polyline<f64>>) -> Self {
        let (chord, extent) = outlines.into_iter().flat_map(PlineSource::iter_segments).fold((f64::INFINITY, 0.0_f64), |(shortest, extent), (start, end)| {
            let span = (end.x - start.x).abs().max((end.y - start.y).abs());
            let farthest = extent.max(start.x.abs()).max(start.y.abs()).max(end.x.abs()).max(end.y.abs());
            (
                match span {
                    0.0 => shortest,
                    _ => shortest.min(span),
                },
                farthest,
            )
        });
        let exponent = f64::from(f64::MAX_EXP - 1);
        let upper = (exponent / 4.0 - extent.log2().ceil()).clamp(-exponent, exponent);
        Self(match extent {
            0.0 => 1.0,
            _ => (-chord.log2().floor()).clamp(-exponent, upper).exp2(),
        })
    }

    pub(crate) const fn inverse(self) -> Self { Self(self.0.recip()) }

    pub(crate) fn length(self, length: f64) -> f64 { length * self.0 }

    pub(crate) fn point(self, point: Vector2<f64>) -> Vector2<f64> { Vector2::new(point.x * self.0, point.y * self.0) }

    pub(crate) fn vertices(self, outline: &polyline::Polyline<f64>) -> impl Iterator<Item = PlineVertex<f64>> {
        outline.iter_vertexes().map(move |vertex| PlineVertex::new(vertex.x * self.0, vertex.y * self.0, vertex.bulge))
    }

    pub(crate) fn outline(self, outline: &polyline::Polyline<f64>) -> polyline::Polyline<f64> {
        polyline::Polyline { vertex_data: self.vertices(outline).collect(), is_closed: outline.is_closed, userdata: outline.userdata.clone() }
    }

    pub(crate) fn indexed(self, outline: &IndexedPolyline<f64>) -> Cow<'_, IndexedPolyline<f64>> {
        match self.0 {
            1.0 => Cow::Borrowed(outline),
            _ => Cow::Owned(IndexedPolyline::new(self.outline(&outline.polyline))),
        }
    }
}

pub(crate) fn boundary(shape: &Shape<f64>, index: usize) -> &IndexedPolyline<f64> { index.checked_sub(shape.ccw_plines.len()).map_or_else(|| &shape.ccw_plines[index], |hole| &shape.cw_plines[hole]) }

fn nested<I, R>(polygons: I, tolerance: StrictlyPositiveFinite) -> Result<Region, PlanarError>
where
    I: IntoIterator<Item = (usize, R)>,
    R: IntoIterator<Item = Result<IndexedPolyline<f64>, Defect>>,
{
    let (kept, refused): (Vec<_>, Vec<_>) = polygons
        .into_iter()
        .flat_map(|(polygon, rings)| rings.into_iter().enumerate().map(move |(ring, outline)| outline.map(|outline| ([polygon, ring], outline)).map_err(|defect| ([polygon, ring], defect))))
        .partition_result();
    let grouped = kept.into_iter().chunk_by(|([polygon, _], _)| *polygon);
    let loops = grouped.into_iter().filter_map(|(_, mut group)| group.next().filter(|([_, ring], _)| *ring == 0).map(|exterior| (exterior, group))).enumerate().flat_map(
        |(owner, ((subject, exterior), holes))| iter::once(Either::Left(((subject, None), exterior))).chain(holes.map(move |(interior, hole)| Either::Right(((interior, Some(owner)), hole)))),
    );
    enclosed(loops, refused, tolerance).map_err(|rings| PlanarError::Region { rings })
}

pub(crate) fn resulting<B, H, V>(bodies: B, holes: H, tolerance: StrictlyPositiveFinite) -> Result<Region, PlanarError>
where
    B: IntoIterator<Item = V>,
    H: IntoIterator<Item = V>,
    V: IntoIterator<Item = PlineVertex<f64>>,
{
    fn split(vertices: Vec<PlineVertex<f64>>, tolerance: StrictlyPositiveFinite) -> Result<Vec<IndexedPolyline<f64>>, Defect> {
        match checked::<{ Closure::Closed }>(vertices.iter().copied(), tolerance) {
            Ok(outline) => Ok(vec![outline]),
            Err(Defect::Collapsed) => Ok(Vec::new()),
            Err(Defect::SelfIntersecting { points }) => lobes(vertices, points, tolerance),
            Err(defect @ (Defect::NonFinite { .. } | Defect::Unenclosed | Defect::Overlapping)) => Err(defect),
        }
    }

    fn lobes(vertices: Vec<PlineVertex<f64>>, points: NEVec<Point2<f64>>, tolerance: StrictlyPositiveFinite) -> Result<Vec<IndexedPolyline<f64>>, Defect> {
        let reach = tolerance.get();
        let crosses = |at| points.iter().any(|point| Vector2::new(point.x, point.y).fuzzy_eq_eps(at, reach));
        let mut path = Vec::with_capacity(vertices.len());
        let lobes = vertices
            .into_iter()
            .filter_map(|vertex| {
                let at = vertex.pos();
                let revisit = crosses(at).then(|| path.iter().rposition(|previous: &PlineVertex<f64>| previous.pos().fuzzy_eq_eps(at, reach))).flatten();
                let lobe = revisit.map(|start| path.split_off(start));
                path.push(vertex);
                lobe
            })
            .collect_vec();
        match lobes.len() {
            0 => Err(Defect::SelfIntersecting { points }),
            _ => iter::chain(lobes, [path]).map(|piece| checked::<{ Closure::Closed }>(piece.into_iter(), tolerance)).filter(|outline| !matches!(outline, Err(Defect::Collapsed))).collect(),
        }
    }

    let oriented = |index, body, pieces: Vec<IndexedPolyline<f64>>| {
        let whole = pieces.iter().map(|piece| piece.polyline.area()).sum::<f64>() < 0.0;
        pieces.into_iter().map(move |piece| {
            let along = (piece.polyline.area() < 0.0) == whole;
            Ok(match ((index, None), piece) {
                subject if along == body => Either::Left(subject),
                subject => Either::Right(subject),
            })
        })
    };
    let (kept, refused): (Vec<_>, Vec<_>) = bodies
        .into_iter()
        .map(Either::Left)
        .chain(holes.into_iter().map(Either::Right))
        .enumerate()
        .flat_map(|(index, role)| {
            let body = role.is_left();
            match split(role.into_inner().into_iter().collect(), tolerance) {
                Err(defect) => Either::Left(iter::once(Err((index, defect)))),
                Ok(pieces) => Either::Right(oriented(index, body, pieces)),
            }
        })
        .partition_result();
    enclosed(kept, refused, tolerance).map_err(|loops| PlanarError::Output { loops })
}

fn enclosed<S, L, R>(loops: L, refused: R, tolerance: StrictlyPositiveFinite) -> Result<Region, NEVec<(S, Defect)>>
where
    S: Copy + Ord,
    L: IntoIterator<Item = Either<((S, Option<usize>), IndexedPolyline<f64>), ((S, Option<usize>), IndexedPolyline<f64>)>>,
    R: IntoIterator<Item = (S, Defect)>,
{
    let (bodies, holes): (Vec<_>, Vec<_>) = loops.into_iter().partition_map(convert::identity);
    let ((body_subjects, bodies), (hole_subjects, holes)): ((Vec<_>, Vec<_>), (Vec<_>, Vec<_>)) = (bodies.into_iter().unzip(), holes.into_iter().unzip());
    let shape = oriented(bodies, holes);
    let scaling = Scaling::of(iter::chain(&shape.ccw_plines, &shape.cw_plines).map(|ring| &ring.polyline));
    let framed = iter::chain(&shape.ccw_plines, &shape.cw_plines).map(|ring| LazyCell::new(move || scaling.indexed(ring))).collect_vec();
    let (pos_equal_eps, plines_index) = (scaling.length(tolerance.get()), &shape.plines_index);
    let remains = |left: &IndexedPolyline<f64>, right: &IndexedPolyline<f64>, operation: BooleanOp| {
        let BooleanResult { pos_plines: kept, neg_plines: carved, .. } =
            left.polyline.boolean_opt(&right.polyline, operation, &PlineBooleanOptions { pline1_aabb_index: Some(&left.spatial_index), pos_equal_eps, collapsed_area_eps: None });
        iter::chain(&kept, &carved).any(|piece| !collapsed(&piece.pline, pos_equal_eps))
    };
    let nesting = |first: &IndexedPolyline<f64>, second: &IndexedPolyline<f64>| match first
        .polyline
        .contains_opt(&second.polyline, &PlineContainsOptions { pline1_aabb_index: Some(&first.spatial_index), pos_equal_eps })
    {
        PlineContainsResult::Disjoint => None,
        PlineContainsResult::Pline1InsidePline2 => Some([true, false]),
        PlineContainsResult::Pline2InsidePline1 => Some([false, true]),
        PlineContainsResult::Intersected | PlineContainsResult::InvalidInput =>
            remains(first, second, BooleanOp::And).then(|| [!remains(first, second, BooleanOp::Not), !remains(second, first, BooleanOp::Not)]),
    };
    let mut containers = vec![Vec::new(); framed.len()];
    let mut overlapping = FixedBitSet::with_capacity(framed.len());
    iter::chain(&shape.ccw_plines, &shape.cw_plines)
        .enumerate()
        .flat_map(|(first, outline)| {
            outline
                .spatial_index
                .bounds()
                .into_iter()
                .flat_map(move |bounds| plines_index.query_iter(bounds.min_x, bounds.min_y, bounds.max_x, bounds.max_y).filter(move |&second| second > first).map(move |second| (first, second)))
        })
        .for_each(|(first, second)| match nesting(&framed[first], &framed[second]) {
            Some([true, false]) => containers[first].push(second),
            Some([false, true]) => containers[second].push(first),
            Some([true, true] | [false, false]) => overlapping.extend([first, second]),
            None => (),
        });
    let area = |&index: &usize| boundary(&shape, index).polyline.area().abs();
    let solid = shape.ccw_plines.len();
    let subjects = iter::chain(&body_subjects, &hole_subjects).enumerate();
    let enclosure = subjects.clone().flat_map(|(index, (_, owner))| {
        let outer = &containers[index];
        let body = index < solid;
        let depth = outer
            .iter()
            .map(|outer| match outer.cmp(&solid) {
                Ordering::Less => 1,
                Ordering::Equal | Ordering::Greater => -1,
            })
            .sum::<i32>();
        let owned = owner.is_none_or(|owner| outer.contains(&owner));
        match (!body && (!owned || outer.is_empty()), depth == i32::from(!body)) {
            (true, _) => [Some((index, Defect::Unenclosed)), None],
            (false, true) => [None, None],
            (false, false) => [Some((index, Defect::Overlapping)), outer.iter().min_by(|left, right| area(left).total_cmp(&area(right))).map(|&outer| (outer, Defect::Overlapping))],
        }
    });
    let defects = enclosure
        .flatten()
        .chain(overlapping.ones().map(|index| (index, Defect::Overlapping)))
        .unique_by(|(index, _)| *index)
        .map(|(index, defect)| (index.checked_sub(solid).map_or_else(|| body_subjects[index].0, |hole| hole_subjects[hole].0), defect));
    match iter::chain(refused, defects).sorted_by_key(|(subject, _)| *subject).dedup().try_into_nonempty_iter().map(NonEmptyIterator::collect::<NEVec<_>>) {
        Some(defects) => Err(defects),
        None => subjects
            .skip(solid)
            .map(|(hole, &(subject, _))| {
                containers[hole].iter().filter(|&&body| body < solid).min_by(|left, right| area(left).total_cmp(&area(right))).copied().ok_or_else(|| NEVec::new((subject, Defect::Unenclosed)))
            })
            .collect::<Result<Vec<_>, _>>()
            .map(|owners| Region { shape, owners }),
    }
}

fn oriented<B, H>(bodies: B, holes: H) -> Shape<f64>
where
    B: IntoIterator<Item = IndexedPolyline<f64>>,
    H: IntoIterator<Item = IndexedPolyline<f64>>,
{
    let turned = |role: PlineOrientation| {
        move |IndexedPolyline { polyline: outline, .. }: IndexedPolyline<f64>| match outline {
            mut reversed if reversed.orientation() != role => {
                reversed.invert_direction_mut();
                reversed
            }
            kept => kept,
        }
    };
    Shape::from_plines(bodies.into_iter().map(turned(PlineOrientation::CounterClockwise)).chain(holes.into_iter().map(turned(PlineOrientation::Clockwise))))
}

fn rings(region: &Region) -> impl Iterator<Item = (&IndexedPolyline<f64>, Vec<&IndexedPolyline<f64>>)> {
    let Shape { ccw_plines: bodies, cw_plines: holes, .. } = &region.shape;
    let mut owned = iter::zip(region.owners.iter().copied(), holes).into_group_map();
    bodies.iter().enumerate().map(move |(body, outline)| (outline, owned.remove(&body).unwrap_or_default()))
}
