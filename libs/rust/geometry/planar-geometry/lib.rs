#![feature(cmp_minmax, min_adt_const_params, mut_restriction)]

use core::borrow::Borrow;
use core::cell::LazyCell;
use core::cmp::Ordering;
use core::marker::ConstParamTy;
use core::{convert, fmt, iter};

use cavalier_contours::core::math::Vector2;
use cavalier_contours::polyline::internal::pline_intersects;
use cavalier_contours::polyline::{
    self, BooleanOp, BooleanResult, PlineBasicIntersect, PlineBooleanOptions, PlineContainsOptions, PlineContainsResult, PlineCreation as _, PlineOrientation, PlineSource as _, PlineSourceMut as _,
    PlineVertex,
};
use cavalier_contours::shape_algorithms::{IndexedPolyline, Shape};
use either::Either;
use geo_types::{LineString, MultiPolygon, Polygon};
use itertools::Itertools as _;
use nalgebra::{Point2, Reflection2, Similarity2};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use spade::InsertionError;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, ConstParamTy)]
pub enum Closure {
    Open,
    Closed,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Polyline<const CLOSURE: Closure> {
    pub mut(self) outline: IndexedPolyline<f64>,
    pub mut(self) lengths: NEVec<f64>,
}

impl<const CLOSURE: Closure> Polyline<CLOSURE> {
    pub fn new<I>(vertices: I, tolerance: StrictlyPositiveFinite) -> Result<Self, PlanarError>
    where I: IntoIterator<Item = (Point2<f64>, f64)> {
        indexed(vertices.into_iter().map(|(position, bulge)| PlineVertex::new(position.x, position.y, bulge)), tolerance)
    }

    pub fn from_line_string(line: &LineString<f64>, tolerance: StrictlyPositiveFinite) -> Result<Self, PlanarError> { indexed(straight(line), tolerance) }

    pub fn points(&self, tolerance: StrictlyPositiveFinite) -> Result<Vec<Point2<f64>>, PlanarError> { flattened(&self.outline.polyline, tolerance).map(|points| points.map(Point2::from).collect()) }

    pub fn to_line_string(&self, tolerance: StrictlyPositiveFinite) -> Result<LineString<f64>, PlanarError> {
        flattened(&self.outline.polyline, tolerance).map(|points| match CLOSURE {
            Closure::Open => points.collect(),
            Closure::Closed => points.chain(iter::once(self.outline.polyline.at(0)).map(|first| [first.x, first.y])).collect(),
        })
    }

    pub fn transformed(&self, placement: &Similarity2<f64>, mirror: Option<&Reflection2<f64>>, tolerance: StrictlyPositiveFinite) -> Result<Self, PlanarError> {
        indexed(placed(&self.outline.polyline, placement, mirror), tolerance)
    }
}

#[derive(Debug, Clone)]
pub struct Region {
    pub mut(self) shape: Shape<f64>,
    owners: Vec<usize>,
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

    #[must_use]
    pub fn polygons(&self) -> Vec<(Polyline<{ Closure::Closed }>, Vec<Polyline<{ Closure::Closed }>>)> {
        rings(self).map(|(body, holes)| (measured(body.clone()), holes.into_iter().map(|hole| measured(hole.clone())).collect())).collect()
    }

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
}

impl From<Polyline<{ Closure::Closed }>> for Region {
    fn from(value: Polyline<{ Closure::Closed }>) -> Self { Self { shape: oriented([value.outline], iter::empty()), owners: Vec::new() } }
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct Scaling(f64);

impl Scaling {
    fn of<'outline>(outlines: impl IntoIterator<Item = &'outline polyline::Polyline<f64>>) -> Self {
        Self(
            outlines
                .into_iter()
                .flat_map(|outline| outline.iter_segments().map(|(start, end)| polyline::seg_length(start, end)))
                .filter(|&length| length > 0.0)
                .min_by(f64::total_cmp)
                .map_or(1.0, |shortest| (-shortest.log2().floor()).exp2()),
        )
    }

    const fn inverse(self) -> Self { Self(self.0.recip()) }

    fn length(self, length: f64) -> f64 { length * self.0 }

    fn point(self, point: Vector2<f64>) -> Vector2<f64> { Vector2::new(point.x * self.0, point.y * self.0) }

    fn vertices(self, outline: &polyline::Polyline<f64>) -> impl Iterator<Item = PlineVertex<f64>> {
        outline.iter_vertexes().map(move |vertex| PlineVertex::new(vertex.x * self.0, vertex.y * self.0, vertex.bulge))
    }

    fn outline(self, outline: &polyline::Polyline<f64>) -> polyline::Polyline<f64> {
        polyline::Polyline { vertex_data: self.vertices(outline).collect(), is_closed: outline.is_closed, userdata: outline.userdata.clone() }
    }

    fn indexed(self, outline: &polyline::Polyline<f64>) -> IndexedPolyline<f64> { IndexedPolyline::new(self.outline(outline)) }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, thiserror::Error)]
pub enum Defect {
    #[error("non-finite at vertex {vertex}")]
    NonFinite { vertex: usize },
    #[error("collapsed")]
    Collapsed,
    #[error("self-intersecting at {} points, first at {}", points.len(), points.first())]
    SelfIntersecting { points: NEVec<Point2<f64>> },
    #[error("outside its exterior")]
    Unenclosed,
    #[error("overlapping")]
    Overlapping,
}

#[derive(Debug, thiserror::Error)]
pub enum PlanarError {
    #[error("polyline is {defect}")]
    Invalid { defect: Defect },
    #[error("{}", rings.iter().map(|([polygon, ring], defect)| fmt::from_fn(move |formatter| write!(formatter, "ring {ring} of polygon {polygon} is {defect}"))).format(", "))]
    Region { rings: NEVec<([usize; 2], Defect)> },
    #[error("{}", loops.iter().map(|(index, defect)| fmt::from_fn(move |formatter| write!(formatter, "output loop {index} is {defect}"))).format(", "))]
    Output { loops: NEVec<(usize, Defect)> },
    #[error("arcs cannot be flattened within {tolerance}")]
    Flattening { tolerance: StrictlyPositiveFinite },
    #[error("{} constraint segments cross another, first from {} to {}", .segments.len(), .segments.first()[0], .segments.first()[1])]
    Crossing { segments: NEVec<[Point2<f64>; 2]> },
    #[error("{}", sites.iter().map(|(site, source)| fmt::from_fn(move |formatter| write!(formatter, "site {site} is refused as {source}"))).format(", "))]
    Insertion { sites: NEVec<(usize, InsertionError)> },
    #[error("triangulation refused positions")]
    Extent { source: InsertionError },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn winding_number(region: &Region, point: Point2<f64>, tolerance: StrictlyPositiveFinite) -> Option<i32> {
    (point.x.is_finite() && point.y.is_finite()).then_some(())?;
    let (at, reach) = (Vector2::new(point.x, point.y), tolerance.get());
    let [min_x, min_y, max_x, max_y] = [point.x - reach, point.y - reach, point.x + reach, point.y + reach];
    region
        .shape
        .plines_index
        .query_iter(min_x, min_y, max_x, max_y)
        .map(|index| boundary(&region.shape, index))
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

pub fn boolean(left: &Polyline<{ Closure::Closed }>, right: &Polyline<{ Closure::Closed }>, operation: BooleanOp, tolerance: StrictlyPositiveFinite) -> Result<Region, PlanarError> {
    let scaling = Scaling::of([&left.outline.polyline, &right.outline.polyline]);
    let IndexedPolyline { polyline: first, spatial_index } = scaling.indexed(&left.outline.polyline);
    let BooleanResult { pos_plines: bodies, neg_plines: holes, .. } = first.boolean_opt(&scaling.outline(&right.outline.polyline), operation, &PlineBooleanOptions {
        pline1_aabb_index: Some(&spatial_index),
        pos_equal_eps: scaling.length(tolerance.get()),
        collapsed_area_eps: None,
    });
    let restored = scaling.inverse();
    resulting(bodies.iter().map(|body| restored.vertices(&body.pline)), holes.iter().map(|hole| restored.vertices(&hole.pline)), tolerance)
}

fn checked<const CLOSURE: Closure>(vertices: impl Iterator<Item = PlineVertex<f64>>, tolerance: StrictlyPositiveFinite) -> Result<IndexedPolyline<f64>, Defect> {
    let source = polyline::Polyline::from_iter(vertices, match CLOSURE {
        Closure::Open => false,
        Closure::Closed => true,
    });
    source.iter_vertexes().position(|vertex| ![vertex.x, vertex.y, vertex.bulge].into_iter().all(f64::is_finite)).map_or(Ok(()), |vertex| Err(Defect::NonFinite { vertex }))?;
    let distinct = source.remove_repeat_pos(tolerance.get()).unwrap_or(source);
    (distinct.vertex_count() > 1).ok_or(Defect::Collapsed)?;
    let outline = IndexedPolyline::new(distinct);
    let crossings = || {
        let scaling = Scaling::of([&outline.polyline]);
        let IndexedPolyline { polyline: framed, spatial_index } = scaling.indexed(&outline.polyline);
        pline_intersects::all_self_intersects_as_basic(&framed, &spatial_index, true, scaling.length(tolerance.get()))
            .into_iter()
            .map(|PlineBasicIntersect { point, .. }| scaling.inverse().point(point))
            .map(|point| Point2::new(point.x, point.y))
            .try_into_nonempty_iter()
            .map(NonEmptyIterator::collect::<NEVec<_>>)
    };
    match CLOSURE {
        Closure::Closed if collapsed(&outline.polyline, tolerance.get()) => Err(Defect::Collapsed),
        Closure::Closed => crossings().map_or(Ok(()), |points| Err(Defect::SelfIntersecting { points })),
        Closure::Open => Ok(()),
    }?;
    Ok(outline)
}

fn measured<const CLOSURE: Closure>(outline: IndexedPolyline<f64>) -> Polyline<CLOSURE> {
    let first = polyline::seg_length(outline.polyline.at(0), outline.polyline.at(1));
    let rest = outline
        .polyline
        .iter_segments()
        .skip(1)
        .scan(first, |length, (start, end)| {
            *length += polyline::seg_length(start, end);
            Some(*length)
        })
        .collect_vec();
    Polyline { outline, lengths: NEVec::from((first, rest)) }
}

fn indexed<const CLOSURE: Closure>(vertices: impl Iterator<Item = PlineVertex<f64>>, tolerance: StrictlyPositiveFinite) -> Result<Polyline<CLOSURE>, PlanarError> {
    checked::<CLOSURE>(vertices, tolerance).map(measured).map_err(|defect| PlanarError::Invalid { defect })
}

fn surviving<const CLOSURE: Closure>(vertices: impl Iterator<Item = PlineVertex<f64>>, tolerance: StrictlyPositiveFinite) -> Result<Option<IndexedPolyline<f64>>, PlanarError> {
    match checked::<CLOSURE>(vertices, tolerance) {
        Ok(outline) => Ok(Some(outline)),
        Err(Defect::Collapsed) => Ok(None),
        Err(defect @ (Defect::NonFinite { .. } | Defect::SelfIntersecting { .. } | Defect::Unenclosed | Defect::Overlapping)) => Err(PlanarError::Invalid { defect }),
    }
}

fn straight(line: &LineString<f64>) -> impl Iterator<Item = PlineVertex<f64>> { line.coords().map(|coord| PlineVertex::new(coord.x, coord.y, 0.0)) }

fn placed<'source>(outline: &'source polyline::Polyline<f64>, placement: &'source Similarity2<f64>, mirror: Option<&'source Reflection2<f64>>) -> impl Iterator<Item = PlineVertex<f64>> {
    outline.iter_vertexes().map(move |vertex| {
        let (position, bulge) = match mirror {
            Some(reflection) => {
                let mut coordinates = nalgebra::Vector2::new(vertex.x, vertex.y);
                reflection.reflect(&mut coordinates);
                (Point2::from(coordinates), -vertex.bulge)
            }
            None => (Point2::new(vertex.x, vertex.y), vertex.bulge),
        };
        let moved = placement.transform_point(&position);
        PlineVertex::new(moved.x, moved.y, bulge)
    })
}

fn flattened(polyline: &polyline::Polyline<f64>, tolerance: StrictlyPositiveFinite) -> Result<impl ExactSizeIterator<Item = [f64; 2]> + use<>, PlanarError> {
    polyline.arcs_to_approx_lines(tolerance.get()).map(|lines| lines.vertex_data.into_iter().map(|vertex| [vertex.x, vertex.y])).ok_or(PlanarError::Flattening { tolerance })
}

fn collapsed(outline: &polyline::Polyline<f64>, reach: f64) -> bool { 2.0 * outline.area().abs() <= reach * outline.path_length() }

fn segment(path: &polyline::Polyline<f64>, index: usize) -> (PlineVertex<f64>, PlineVertex<f64>) { (path.at(index), path.at(path.next_wrapping_index(index))) }

fn boundary(shape: &Shape<f64>, index: usize) -> &IndexedPolyline<f64> { index.checked_sub(shape.ccw_plines.len()).map_or_else(|| &shape.ccw_plines[index], |hole| &shape.cw_plines[hole]) }

fn nested<I, R>(polygons: I, tolerance: StrictlyPositiveFinite) -> Result<Region, PlanarError>
where
    I: IntoIterator<Item = (usize, R)>,
    R: IntoIterator<Item = Result<IndexedPolyline<f64>, Defect>>,
{
    let (kept, refused): (Vec<_>, Vec<Vec<_>>) = polygons
        .into_iter()
        .map(|(polygon, rings)| {
            let (valid, refused): (Vec<_>, Vec<_>) = rings.into_iter().enumerate().partition_map(|(ring, outline)| match outline {
                Ok(outline) => Either::Left((ring, outline)),
                Err(defect) => Either::Right(([polygon, ring], defect)),
            });
            let (exterior, holes): (Vec<_>, Vec<_>) = valid.into_iter().partition(|&(ring, _)| ring == 0);
            (exterior.into_iter().next().map(|(_, exterior)| (polygon, exterior, holes)), refused)
        })
        .unzip();
    enclosed(
        kept.into_iter().flatten().enumerate().flat_map(|(body, (polygon, exterior, holes))| {
            iter::once(Either::Left((([polygon, 0], None), exterior))).chain(holes.into_iter().map(move |(ring, hole)| Either::Right((([polygon, ring], Some(body)), hole))))
        }),
        refused.into_iter().flatten(),
        tolerance,
    )
    .map_err(|rings| PlanarError::Region { rings })
}

fn resulting<B, H, V>(bodies: B, holes: H, tolerance: StrictlyPositiveFinite) -> Result<Region, PlanarError>
where
    B: IntoIterator<Item = V>,
    H: IntoIterator<Item = V>,
    V: IntoIterator<Item = PlineVertex<f64>>,
{
    let (kept, refused): (Vec<Vec<_>>, Vec<_>) = bodies
        .into_iter()
        .map(Either::Left)
        .chain(holes.into_iter().map(Either::Right))
        .enumerate()
        .map(|(index, role)| {
            let body = role.is_left();
            let vertices = role.into_inner().into_iter().collect_vec();
            let reach = tolerance.get();
            let outcome = checked::<{ Closure::Closed }>(vertices.iter().copied(), tolerance);
            let (points, revisits) = match &outcome {
                Err(Defect::SelfIntersecting { points }) => (points.as_ref().as_slice(), vertices.as_slice()),
                Ok(_) | Err(Defect::NonFinite { .. } | Defect::Collapsed | Defect::Unenclosed | Defect::Overlapping) => (&[][..], &[][..]),
            };
            let (rest, lobes) = revisits.iter().fold((imbl::Vector::new(), imbl::Vector::new()), |(path, lobes), vertex| {
                if points.iter().any(|point| Vector2::new(point.x, point.y).fuzzy_eq_eps(vertex.pos(), reach))
                    && let Some(start) = path.iter().rposition(|earlier: &PlineVertex<f64>| earlier.pos().fuzzy_eq_eps(vertex.pos(), reach))
                {
                    let (kept, lobe) = path.split_at(start);
                    (kept + imbl::Vector::unit(*vertex), lobes + imbl::Vector::unit(lobe))
                } else {
                    (path + imbl::Vector::unit(*vertex), lobes)
                }
            });
            let pieces = match outcome {
                Ok(outline) => Ok(vec![outline]),
                Err(Defect::Collapsed) => Ok(Vec::new()),
                Err(Defect::SelfIntersecting { .. }) if !lobes.is_empty() => iter::chain(lobes, [rest])
                    .map(|piece| checked::<{ Closure::Closed }>(piece.into_iter(), tolerance))
                    .filter(|outline| outline.as_ref().err() != Some(&Defect::Collapsed))
                    .collect::<Result<Vec<_>, _>>(),
                Err(defect @ (Defect::NonFinite { .. } | Defect::SelfIntersecting { .. } | Defect::Unenclosed | Defect::Overlapping)) => Err(defect),
            }
            .map_err(|defect| (index, defect))?;
            let whole = pieces.iter().map(|piece| piece.polyline.area()).sum::<f64>() < 0.0;
            Ok::<Vec<_>, (usize, Defect)>(
                pieces
                    .into_iter()
                    .map(|piece| {
                        let along = (piece.polyline.area() < 0.0) == whole;
                        match ((index, None), piece) {
                            subject if along == body => Either::Left(subject),
                            subject => Either::Right(subject),
                        }
                    })
                    .collect(),
            )
        })
        .partition_result();
    enclosed(kept.into_iter().flatten(), refused, tolerance).map_err(|loops| PlanarError::Output { loops })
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
    let framed = LazyCell::new(|| iter::chain(&shape.ccw_plines, &shape.cw_plines).map(|ring| scaling.indexed(&ring.polyline)).collect_vec());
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
    let (contained, overlapping): (Vec<_>, Vec<_>) = iter::chain(&shape.ccw_plines, &shape.cw_plines)
        .enumerate()
        .flat_map(|(first, outline)| {
            outline
                .spatial_index
                .bounds()
                .into_iter()
                .flat_map(move |bounds| plines_index.query_iter(bounds.min_x, bounds.min_y, bounds.max_x, bounds.max_y).filter(move |&second| second > first).map(move |second| (first, second)))
        })
        .filter_map(|(first, second)| nesting(&framed[first], &framed[second]).map(|within| (first, second, within)))
        .partition_map(|(first, second, within)| match within {
            [true, false] => Either::Left((first, second)),
            [false, true] => Either::Left((second, first)),
            [true, true] | [false, false] => Either::Right([first, second]),
        });
    let containers = contained.into_iter().into_group_map();
    let area = |&index: &usize| boundary(&shape, index).polyline.area().abs();
    let solid = shape.ccw_plines.len();
    let subjects = iter::chain(&body_subjects, &hole_subjects).enumerate();
    let enclosure = subjects.clone().flat_map(|(index, (_, owner))| {
        let outer = containers.get(&index).map_or(&[][..], Vec::as_slice);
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
    let defects = enclosure.flatten().chain(overlapping.into_iter().flatten().map(|index| (index, Defect::Overlapping))).unique_by(|(index, _)| *index).map(|(index, defect)| {
        let boundary = body_subjects.len();
        (if index < boundary { body_subjects[index].0 } else { hole_subjects[index - boundary].0 }, defect)
    });
    match iter::chain(refused, defects).sorted_by_key(|(subject, _)| *subject).dedup().try_into_nonempty_iter().map(NonEmptyIterator::collect::<NEVec<_>>) {
        Some(defects) => Err(defects),
        None => subjects
            .skip(solid)
            .map(|(hole, &(subject, _))| {
                containers
                    .get(&hole)
                    .into_iter()
                    .flatten()
                    .filter(|&&body| body < solid)
                    .min_by(|left, right| area(left).total_cmp(&area(right)))
                    .copied()
                    .ok_or_else(|| NEVec::new((subject, Defect::Unenclosed)))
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
    let owned = iter::zip(region.owners.iter().copied(), holes).into_group_map();
    bodies.iter().enumerate().map(move |(body, outline)| (outline, owned.get(&body).cloned().unwrap_or_default()))
}

fn position(point: impl Into<[f64; 2]>) -> spade::Point2<f64> { spade::mitigate_underflow(point.into().into()) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cells;
mod offsets;
mod paths;
mod triangulation;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use cells::voronoi;
pub use offsets::{parallel, region};
pub use paths::{Clearance, Station, clearance, closest, intersections, pieces, slice, station};
pub use triangulation::Triangulation;
