use core::borrow::Borrow;
use core::cell::LazyCell;
use core::cmp::Ordering;
use core::iter;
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
use static_aabb2d_index::{StaticAABB2DIndex, StaticAABB2DIndexBuildError, StaticAABB2DIndexBuilder};
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::paths::{Closure, Polyline, checked, collapsed, flattened, measured, placed, segment, segment_closest, signed_area, spatially_indexed, straight};
use crate::{Defect, PlanarError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Region {
    pub(crate) mut(self) shape: Shape<f64>,
    pub(crate) mut(self) owners: Vec<usize>,
}

impl Region {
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

    pub(crate) fn empty() -> Self { Self { shape: Shape::empty(), owners: Vec::new() } }

    #[must_use]
    pub fn area(&self) -> f64 { self.outlines().map(|ring| signed_area(&ring.polyline)).sum() }

    #[must_use]
    pub const fn is_empty(&self) -> bool { self.shape.ccw_plines.is_empty() }

    #[must_use]
    pub fn winding_number(&self, point: Point2<f64>, tolerance: StrictlyPositiveFinite) -> Option<i32> {
        (point.x.is_finite() && point.y.is_finite()).then_some(())?;
        let (at, reach) = (Vector2::new(point.x, point.y), tolerance.get());
        let [min_x, min_y, max_x, max_y] = [point.x - reach, point.y - reach, point.x + reach, point.y + reach];
        let mut stack = Vec::new();
        self.shape
            .plines_index
            .query_iter(min_x, min_y, max_x, max_y)
            .map(|index| boundary(&self.shape, index))
            .map(|IndexedPolyline { polyline: outline, spatial_index }| {
                spatial_index
                    .query_iter_with_stack(min_x, min_y, max_x, max_y, &mut stack)
                    .all(|index| {
                        let (start, end) = segment(outline, index);
                        let near = segment_closest(start, end, at, reach) - at;
                        near.x.hypot(near.y) > reach
                    })
                    .then(|| outline.winding_number(at))
            })
            .sum()
    }

    pub(crate) fn outlines(&self) -> impl Iterator<Item = &IndexedPolyline<f64>> { iter::chain(&self.shape.ccw_plines, &self.shape.cw_plines) }

    #[must_use]
    pub fn polygons(&self) -> Vec<(Polyline<{ Closure::Closed }>, Vec<Polyline<{ Closure::Closed }>>)> {
        let mut polygons = self.shape.ccw_plines.iter().map(|ring| (measured(ring.clone()), Vec::new())).collect_vec();
        iter::zip(&self.owners, &self.shape.cw_plines).for_each(|(&owner, ring)| polygons[owner].1.push(measured(ring.clone())));
        polygons
    }

    pub fn to_multi_polygon(&self, tolerance: StrictlyPositiveFinite) -> Result<MultiPolygon<f64>, PlanarError> {
        let line = |outline: &IndexedPolyline<f64>| flattened(&outline.polyline, tolerance).map(Iterator::collect::<LineString<_>>);
        let mut polygons = self.shape.ccw_plines.iter().map(|body| line(body).map(|exterior| Polygon::new(exterior, Vec::new()))).collect::<Result<Vec<_>, _>>()?;
        iter::zip(&self.owners, &self.shape.cw_plines).try_for_each(|(&owner, hole)| line(hole).map(|interior| polygons[owner].interiors_push(interior)))?;
        Ok(MultiPolygon::new(polygons))
    }

    pub fn boolean(left: &Polyline<{ Closure::Closed }>, right: &Polyline<{ Closure::Closed }>, operation: BooleanOp, tolerance: StrictlyPositiveFinite) -> Result<Self, PlanarError> {
        let scaling = Scaling::of([&left.outline.polyline, &right.outline.polyline]);
        let BooleanResult { pos_plines: bodies, neg_plines: holes, .. } =
            boolean(&scaling.indexed(&left.outline), &scaling.outline(&right.outline.polyline), operation, scaling.length(tolerance.get()));
        let restored = scaling.inverse();
        resulting(bodies.iter().map(|body| restored.vertices(&body.pline)), holes.iter().map(|hole| restored.vertices(&hole.pline)), tolerance)
    }

    pub fn transformed(&self, placement: &Similarity2<f64>, mirror: Option<&Reflection2<f64>>, tolerance: StrictlyPositiveFinite) -> Result<Self, PlanarError> {
        let Shape { ccw_plines: bodies, cw_plines: holes, .. } = &self.shape;
        resulting(bodies.iter().map(|body| placed(&body.polyline, placement, mirror)), holes.iter().map(|hole| placed(&hole.polyline, placement, mirror)), tolerance)
    }
}

impl From<Polyline<{ Closure::Closed }>> for Region {
    fn from(value: Polyline<{ Closure::Closed }>) -> Self { Self { shape: oriented([value.outline], iter::empty()), owners: Vec::new() } }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct Scaling {
    factor: f64,
    origin: Vector2<f64>,
}

impl Scaling {
    pub(crate) fn of<'outline>(outlines: impl IntoIterator<Item = &'outline polyline::Polyline<f64>>) -> Self {
        let (chord, lower, upper) =
            outlines.into_iter().flat_map(PlineSource::iter_segments).fold((f64::INFINITY, [f64::INFINITY; 2], [f64::NEG_INFINITY; 2]), |(shortest, lower, upper), (start, end)| {
                let span = (end.x - start.x).abs().max((end.y - start.y).abs());
                (
                    match span {
                        0.0 => shortest,
                        _ => shortest.min(span),
                    },
                    [lower[0].min(start.x).min(end.x), lower[1].min(start.y).min(end.y)],
                    [upper[0].max(start.x).max(end.x), upper[1].max(start.y).max(end.y)],
                )
            });
        let extent = iter::chain(lower, upper).map(f64::abs).fold(0.0, f64::max);
        let center = |low: f64, high: f64| {
            let magnitude = low.abs().max(high.abs());
            match magnitude {
                magnitude if magnitude.is_finite() && high - low <= magnitude / 2.0 && magnitude * f64::EPSILON.sqrt() > chord => low.midpoint(high),
                _ => 0.0,
            }
        };
        let origin = Vector2::new(center(lower[0], upper[0]), center(lower[1], upper[1]));
        let exponent = f64::from(f64::MAX_EXP - 1);
        let limit = (exponent / 4.0 - extent.log2().ceil()).clamp(-exponent, exponent);
        let factor = match extent {
            value if value.is_finite() && value > 0.0 => (-chord.log2().floor()).max(0.0).clamp(-exponent, limit).exp2(),
            _ => 1.0,
        };
        Self { factor, origin }
    }

    pub(crate) fn inverse(self) -> Self { Self { factor: self.factor.recip(), origin: self.origin.scale(-self.factor) } }

    pub(crate) fn length(self, length: f64) -> f64 { length * self.factor }

    pub(crate) fn point(self, point: Vector2<f64>) -> Vector2<f64> { (point - self.origin).scale(self.factor) }

    pub(crate) fn vertices(self, outline: &polyline::Polyline<f64>) -> impl Iterator<Item = PlineVertex<f64>> + Clone {
        outline.vertex_data.iter().map(move |vertex| PlineVertex::from_vector2(self.point(vertex.pos()), vertex.bulge))
    }

    pub(crate) fn outline(self, outline: &polyline::Polyline<f64>) -> Cow<'_, polyline::Polyline<f64>> {
        match (self.factor, self.origin.x, self.origin.y) {
            (1.0, 0.0, 0.0) => Cow::Borrowed(outline),
            _ => Cow::Owned(polyline::Polyline { vertex_data: self.vertices(outline).collect(), is_closed: outline.is_closed, userdata: outline.userdata.clone() }),
        }
    }

    pub(crate) fn indexed(self, outline: &IndexedPolyline<f64>) -> Cow<'_, IndexedPolyline<f64>> {
        match self.outline(&outline.polyline) {
            Cow::Borrowed(_) => Cow::Borrowed(outline),
            Cow::Owned(scaled) => Cow::Owned(spatially_indexed(scaled)),
        }
    }

    pub(crate) fn shape(self, region: &Region) -> Cow<'_, Shape<f64>> {
        match (self.factor, self.origin.x, self.origin.y) {
            (1.0, 0.0, 0.0) => Cow::Borrowed(&region.shape),
            _ => Cow::Owned(assembled(
                region.shape.ccw_plines.iter().map(|ring| self.indexed(ring).into_owned()).collect(),
                region.shape.cw_plines.iter().map(|ring| self.indexed(ring).into_owned()).collect(),
            )),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONSTRUCTION]

pub(crate) fn resulting<B, H, V>(bodies: B, holes: H, tolerance: StrictlyPositiveFinite) -> Result<Region, PlanarError>
where
    B: IntoIterator<Item = V>,
    H: IntoIterator<Item = V>,
    V: IntoIterator<Item = PlineVertex<f64>> + Clone,
{
    fn split<V>(vertices: V, tolerance: StrictlyPositiveFinite) -> Result<Either<IndexedPolyline<f64>, Vec<IndexedPolyline<f64>>>, Defect>
    where V: IntoIterator<Item = PlineVertex<f64>> + Clone {
        match checked::<{ Closure::Closed }>(vertices.clone().into_iter(), tolerance) {
            Ok(outline) => Ok(Either::Left(outline)),
            Err(Defect::Collapsed) => Ok(Either::Right(Vec::new())),
            Err(Defect::SelfIntersecting { points }) => lobes(vertices.into_iter(), points, tolerance).map(Either::Right),
            Err(defect) => Err(defect),
        }
    }

    fn lobes(vertices: impl Iterator<Item = PlineVertex<f64>>, points: NEVec<Point2<f64>>, tolerance: StrictlyPositiveFinite) -> Result<Vec<IndexedPolyline<f64>>, Defect> {
        let reach = tolerance.get();
        let crosses = |at| points.iter().any(|point| Vector2::new(point.x, point.y).fuzzy_eq_eps(at, reach));
        let mut path = Vec::with_capacity(vertices.size_hint().0);
        let lobes = vertices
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

    let (mut exteriors, mut interiors, mut refused) = (Vec::new(), Vec::new(), Vec::new());
    bodies.into_iter().map(Either::Left).chain(holes.into_iter().map(Either::Right)).enumerate().for_each(|(index, role)| {
        let side: Either<(), ()> = role.as_ref().map(|_| ());
        let winding = |piece: IndexedPolyline<f64>, area: f64, clockwise: bool| {
            let matching = side.map(|()| piece);
            match area {
                area if (area < 0.0) == clockwise => matching,
                _ => matching.flip(),
            }
        };
        let mut assign = |ring| match ring {
            Either::Left(piece) => exteriors.push((index, piece)),
            Either::Right(piece) => interiors.push(((index, None), piece)),
        };
        match split(role.into_inner(), tolerance) {
            Err(defect) => refused.push((index, defect)),
            Ok(Either::Left(outline)) => assign(side.map(|()| outline)),
            Ok(Either::Right(pieces)) => {
                let areas = pieces.iter().map(|piece| signed_area(&piece.polyline)).collect_vec();
                let clockwise = areas.iter().sum::<f64>() < 0.0;
                iter::zip(pieces, areas).for_each(|(piece, area)| assign(winding(piece, area, clockwise)));
            }
        }
    });
    enclosed(exteriors, interiors, refused, tolerance).map_err(|loops| PlanarError::Output { loops })
}

fn nested<I, R>(polygons: I, tolerance: StrictlyPositiveFinite) -> Result<Region, PlanarError>
where
    I: IntoIterator<Item = (usize, R)>,
    R: IntoIterator<Item = Result<IndexedPolyline<f64>, Defect>>,
{
    let (mut bodies, mut holes, mut refused) = (Vec::new(), Vec::new(), Vec::new());
    polygons.into_iter().for_each(|(polygon, rings)| {
        let mut rings = rings.into_iter().enumerate();
        let owner = match rings.next() {
            Some((ring, Ok(exterior))) => {
                let owner = bodies.len();
                bodies.push(([polygon, ring], exterior));
                Some(owner)
            }
            Some((ring, Err(defect))) => {
                refused.push(([polygon, ring], defect));
                None
            }
            None => None,
        };
        rings.for_each(|(ring, outline)| match (owner, outline) {
            (Some(owner), Ok(hole)) => holes.push((([polygon, ring], Some(owner)), hole)),
            (_, Err(defect)) => refused.push(([polygon, ring], defect)),
            (None, Ok(_)) => (),
        });
    });
    enclosed(bodies, holes, refused, tolerance).map_err(|rings| PlanarError::Region { rings })
}

fn enclosed<S>(
    bodies: Vec<(S, IndexedPolyline<f64>)>,
    holes: Vec<((S, Option<usize>), IndexedPolyline<f64>)>,
    refused: Vec<(S, Defect)>,
    tolerance: StrictlyPositiveFinite,
) -> Result<Region, NEVec<(S, Defect)>>
where
    S: Copy + Ord,
{
    let (body_subjects, bodies) = bodies.into_iter().unzip::<_, _, Vec<_>, Vec<_>>();
    let (hole_subjects, holes) = holes.into_iter().unzip::<_, _, Vec<_>, Vec<_>>();
    let shape = assembled(bodies, holes);
    let scaling = Scaling::of(iter::chain(&shape.ccw_plines, &shape.cw_plines).map(|ring| &ring.polyline));
    let framed = iter::chain(&shape.ccw_plines, &shape.cw_plines).map(|ring| LazyCell::new(move || scaling.indexed(ring))).collect_vec();
    let (pos_equal_eps, plines_index) = (scaling.length(tolerance.get()), &shape.plines_index);

    let remains = |left: &IndexedPolyline<f64>, right: &IndexedPolyline<f64>, operation: BooleanOp| {
        let BooleanResult { pos_plines: kept, neg_plines: carved, .. } = boolean(left, &right.polyline, operation, pos_equal_eps);
        iter::chain(&kept, &carved).any(|piece| !collapsed(&piece.pline, pos_equal_eps))
    };
    let nesting = |first: &IndexedPolyline<f64>, second: &IndexedPolyline<f64>| match first
        .polyline
        .contains_opt(&second.polyline, &PlineContainsOptions { pline1_aabb_index: Some(&first.spatial_index), pos_equal_eps })
    {
        PlineContainsResult::Disjoint => None,
        PlineContainsResult::Pline1InsidePline2 => Some(Ordering::Less),
        PlineContainsResult::Pline2InsidePline1 => Some(Ordering::Greater),
        PlineContainsResult::Intersected | PlineContainsResult::InvalidInput =>
            remains(first, second, BooleanOp::And).then(|| remains(first, second, BooleanOp::Not).cmp(&remains(second, first, BooleanOp::Not))),
    };

    let solid = shape.ccw_plines.len();
    let subject = |index: usize| index.checked_sub(solid).map_or_else(|| (body_subjects[index], None), |hole| hole_subjects[hole]);
    let areas = framed.iter().map(|ring| LazyCell::new(move || signed_area(&ring.polyline).abs())).collect_vec();
    let by_area = |&left: &usize, &right: &usize| areas[left].total_cmp(&areas[right]).then(left.cmp(&right));
    let mut enclosures = vec![(0, None); solid + hole_subjects.len()];
    let mut overlapping = FixedBitSet::with_capacity(framed.len());
    let mut enclose = |inner: usize, outer: usize| {
        let (depth, nearest) = &mut enclosures[inner];
        *depth += match outer.cmp(&solid) {
            Ordering::Less => 1,
            Ordering::Equal | Ordering::Greater => -1,
        };
        *nearest = Some(nearest.map_or(outer, |previous| core::cmp::min_by(previous, outer, by_area)));
    };
    let mut stack = Vec::new();
    iter::chain(&shape.ccw_plines, &shape.cw_plines).enumerate().filter_map(|(index, outline)| outline.spatial_index.bounds().map(|bounds| (index, bounds))).for_each(|(first, bounds)| {
        plines_index.query_iter_with_stack(bounds.min_x, bounds.min_y, bounds.max_x, bounds.max_y, &mut stack).filter(|&second| second > first).for_each(|second| {
            match nesting(&framed[first], &framed[second]) {
                Some(Ordering::Less) => enclose(first, second),
                Some(Ordering::Greater) => enclose(second, first),
                Some(Ordering::Equal) => overlapping.extend([first, second]),
                None => (),
            }
        });
    });

    let enclosure = enclosures.iter().enumerate().flat_map(|(index, &(depth, nearest))| match (index.cmp(&solid), depth, nearest) {
        (Ordering::Less, 0, _) => [None, None],
        (Ordering::Equal | Ordering::Greater, _, None) => [Some((index, Defect::Unenclosed)), None],
        (Ordering::Equal | Ordering::Greater, _, Some(outer)) if subject(index).1.is_some_and(|owner| owner != outer) => [Some((index, Defect::Unenclosed)), None],
        (Ordering::Equal | Ordering::Greater, 1, Some(outer)) if outer < solid => [None, None],
        _ => [Some((index, Defect::Overlapping)), nearest.map(|outer| (outer, Defect::Overlapping))],
    });
    let defects = enclosure.flatten().chain(overlapping.ones().map(|index| (index, Defect::Overlapping))).unique_by(|(index, _)| *index).map(|(index, defect)| (subject(index).0, defect));
    match iter::chain(refused, defects).sorted_by_key(|(index, _)| *index).dedup().try_into_nonempty_iter().map(NonEmptyIterator::collect::<NEVec<_>>) {
        Some(defects) => Err(defects),
        None => Ok(Region { shape: oriented(shape.ccw_plines, shape.cw_plines), owners: enclosures.into_iter().skip(solid).filter_map(|(_, owner)| owner).collect() }),
    }
}

fn oriented<B, H>(bodies: B, holes: H) -> Shape<f64>
where
    B: IntoIterator<Item = IndexedPolyline<f64>>,
    H: IntoIterator<Item = IndexedPolyline<f64>>,
{
    let turned = |role: PlineOrientation| {
        move |mut outline: IndexedPolyline<f64>| match signed_area(&outline.polyline) < 0.0 {
            clockwise if clockwise != (role == PlineOrientation::Clockwise) => {
                outline.polyline.invert_direction_mut();
                spatially_indexed(outline.polyline)
            }
            _ => outline,
        }
    };
    assembled(bodies.into_iter().map(turned(PlineOrientation::CounterClockwise)).collect(), holes.into_iter().map(turned(PlineOrientation::Clockwise)).collect())
}

fn assembled(bodies: Vec<IndexedPolyline<f64>>, holes: Vec<IndexedPolyline<f64>>) -> Shape<f64> {
    match loop_index(iter::chain(&bodies, &holes), bodies.len() + holes.len()) {
        Ok(plines_index) => Shape { ccw_plines: bodies, cw_plines: holes, plines_index },
        Err(_) => Shape::from_plines(iter::chain(bodies, holes).map(|ring| ring.polyline)),
    }
}

pub(crate) fn boolean(source: &IndexedPolyline<f64>, other: &polyline::Polyline<f64>, operation: BooleanOp, pos_equal_eps: f64) -> BooleanResult<polyline::Polyline<f64>> {
    source.polyline.boolean_opt(other, operation, &PlineBooleanOptions { pline1_aabb_index: Some(&source.spatial_index), pos_equal_eps, collapsed_area_eps: None })
}

// --- [BOUNDARIES]

pub(crate) fn boundary(shape: &Shape<f64>, index: usize) -> &IndexedPolyline<f64> { index.checked_sub(shape.ccw_plines.len()).map_or_else(|| &shape.ccw_plines[index], |hole| &shape.cw_plines[hole]) }

pub(crate) fn loop_index<'ring>(rings: impl Iterator<Item = &'ring IndexedPolyline<f64>>, count: usize) -> Result<StaticAABB2DIndex<f64>, StaticAABB2DIndexBuildError> {
    let mut builder = StaticAABB2DIndexBuilder::new(count);
    rings.filter_map(|ring| ring.spatial_index.bounds()).for_each(|bounds| {
        builder.add(bounds.min_x, bounds.min_y, bounds.max_x, bounds.max_y);
    });
    builder.build()
}
