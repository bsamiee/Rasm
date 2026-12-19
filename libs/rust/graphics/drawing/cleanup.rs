use core::cell::Cell;
use core::ops::RangeInclusive;
use core::{cmp, iter};
use std::collections::BTreeMap;
use std::sync::OnceLock;

use geo::{BooleanOps as _, Distance as _, Euclidean, InterpolatableLine as _, Length as _, LineLocatePoint as _};
use geo_types::{Coord, Line, LineString, MultiLineString};
use itertools::{Either, Itertools as _};
use kurbo::{BezPath, ParamCurve as _, PathEl, PathSeg, Shape as _};
use linesweeper::BinaryOp;
use nonempty_collections::NEVec;
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _, walk_tree_prefix};
use rstar::primitives::GeomWithData;
use rstar::{AABB, PointDistance as _, RTree, RTreeObject as _};
use stacksafe::StackSafe;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::radian;
use validated::Validated;

use crate::regions::Region;
use crate::{Element, LineworkError, Path, Side, regions};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[stacksafe::stacksafe]
pub fn clip(elements: impl Into<StackSafe<Vec<Element>>>, region: &Region, keep: Side, tolerance: StrictlyPositiveFinite) -> Result<Vec<Element>, NEVec<LineworkError>> {
    #[stacksafe::stacksafe]
    fn paint(
        elements: StackSafe<Vec<Element>>,
        region: &Region,
        keep: Side,
        masked: bool,
        stroke: &(impl Fn(Path) -> Result<Option<Path>, LineworkError> + Sync),
        area: &(impl Fn(Region) -> Result<Option<Region>, LineworkError> + Sync),
    ) -> Result<Vec<Element>, NEVec<LineworkError>> {
        let maskable = |element: &Element| match element {
            Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } => (!masked).then_some(keep),
            Element::Stroke { .. } | Element::Fill { .. } | Element::Hatch { .. } | Element::Clip { .. } => None,
        };
        let painted = |side: Side, grouped: Vec<Element>| Element::Clip { region: region.clone(), keep: side, elements: grouped.into() };
        elements
            .into_inner()
            .into_iter()
            .enumerate()
            .chunk_by(|(_, element)| maskable(element))
            .into_iter()
            .flat_map(|(mask, run)| match mask {
                Some(side) => Either::Left(iter::once(Either::Right(painted(side, run.map(|(_, element)| element).collect())))),
                None => Either::Right(run.map(Either::Left)),
            })
            .collect::<Vec<_>>()
            .into_par_iter()
            .filter_map(|run| match run {
                Either::Right(clip) => Some(Ok(clip)),
                Either::Left((index, element)) => {
                    let outcome = match element {
                        Element::Stroke { path, pen, linetype } => stroke(path).map(|rest| rest.map(|clipped| Element::Stroke { path: clipped, pen, linetype })).map_err(NEVec::from),
                        Element::Fill { region: shape, color, opacity } => area(shape).map(|rest| rest.map(|clipped| Element::Fill { region: clipped, color, opacity })).map_err(NEVec::from),
                        Element::Hatch { region: shape, pattern, placement, pen } =>
                            area(shape).map(|rest| rest.map(|clipped| Element::Hatch { region: clipped, pattern, placement, pen })).map_err(NEVec::from),
                        Element::Clip { region: mask, keep: side, elements: grouped } => paint(grouped, region, keep, masked || (side == keep && mask == *region), stroke, area)
                            .map(|inner| (!inner.is_empty()).then_some(Element::Clip { region: mask, keep: side, elements: inner.into() })),
                        element @ (Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. }) => Ok(Some(element)),
                    };
                    outcome.map_err(LineworkError::element(index)).transpose()
                }
            })
            .collect::<Validated<Vec<_>, _>>()
            .ok()
    }

    let elements = elements.into();
    match (region.contours.is_empty(), keep) {
        (true, Side::Inside) => Ok(Vec::new()),
        (true, Side::Outside) => Ok(elements.into_inner()),
        (false, keep) => {
            let (op, invert) = match keep {
                Side::Inside => (BinaryOp::Intersection, false),
                Side::Outside => (BinaryOp::Difference, true),
            };
            let bounds = region.bounding_box();
            let polygons = OnceLock::new();
            let clipped = |subpath: &[PathEl]| match (bounds.overlaps(subpath.bounding_box()), invert) {
                (true, _) => {
                    let lines = MultiLineString::new(vec![regions::flattened(subpath.iter().copied(), tolerance)]);
                    let remaining = polygons.get_or_init(|| regions::polygons(region, tolerance)).clip(&lines, invert);
                    match (remaining.0.is_empty(), Euclidean.length(&lines) - Euclidean.length(&remaining) <= tolerance.get()) {
                        (true, _) => Some(Vec::new()),
                        (false, true) => None,
                        (false, false) => Some(rebuilt(remaining.iter().flat_map(LineString::lines), tolerance).into_elements()),
                    }
                }
                (false, true) => None,
                (false, false) => Some(Vec::new()),
            };
            let stroke = |path: Path| {
                let mut subpaths = path.subpaths().enumerate();
                let first = subpaths.find_map(|(index, subpath)| clipped(subpath).map(|replacement| (index, replacement)));
                let reworked = first.map(|(index, replacement)| {
                    let prefix = path.subpaths().take(index).flatten().copied();
                    let suffix = subpaths.flat_map(|(_, subpath)| match clipped(subpath) {
                        Some(pieces) => Either::Left(pieces.into_iter()),
                        None => Either::Right(subpath.iter().copied()),
                    });
                    Path::try_new(prefix.chain(replacement).chain(suffix).collect())
                });
                Ok(Some(reworked.transpose()?.unwrap_or(path)).filter(|remaining| !remaining.is_empty()))
            };
            let area = |shape: Region| match (shape.contours.is_empty(), bounds.overlaps(shape.bounding_box()), invert) {
                (true, ..) | (false, false, false) => Ok(None),
                (false, false, true) => Ok(Some(shape)),
                (false, true, _) => regions::boolean(&shape, [region], op, tolerance).map(|remaining| Some(remaining).filter(|remaining| !remaining.contours.is_empty())),
            };
            paint(elements, region, keep, false, &stroke, &area)
        }
    }
}

#[stacksafe::stacksafe]
pub fn coincident<K>(elements: Vec<Element>, priority: impl Fn(&Element) -> K + Sync, tolerance: StrictlyPositiveFinite) -> Result<Vec<Element>, NEVec<LineworkError>>
where K: Ord + Send {
    #[stacksafe::stacksafe]
    fn children<'elements>(roots: &'elements [Element], element: Option<&'elements Element>) -> &'elements [Element] {
        match element {
            None => roots,
            Some(Element::Clip { elements, .. }) => elements.as_slice(),
            Some(Element::Stroke { .. } | Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. }) => &[],
        }
    }
    #[stacksafe::stacksafe]
    fn pruned(elements: StackSafe<Vec<Element>>, reworked: &mut impl FnMut(Path) -> Result<Option<Path>, LineworkError>) -> Result<Vec<Element>, NEVec<LineworkError>> {
        elements
            .into_inner()
            .into_iter()
            .enumerate()
            .filter_map(|(index, element)| {
                let outcome = match element {
                    Element::Stroke { path, pen, linetype } => reworked(path).map(|rest| rest.map(|clipped| Element::Stroke { path: clipped, pen, linetype })).map_err(NEVec::from),
                    Element::Clip { region, keep, elements: grouped } => pruned(grouped, reworked).map(|inner| (!inner.is_empty()).then_some(Element::Clip { region, keep, elements: inner.into() })),
                    element @ (Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. }) => Ok(Some(element)),
                };
                outcome.map_err(LineworkError::element(index)).transpose()
            })
            .collect::<Validated<Vec<_>, _>>()
            .ok()
    }
    let grid = tolerance.get();
    let (lines, ranks): (Vec<_>, Vec<_>) = walk_tree_prefix(None::<&Element>, |&element| children(&elements, element).iter().map(Some))
        .filter_map(|element| match element? {
            element @ Element::Stroke { path, .. } => Some((element, path)),
            Element::Clip { .. } | Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } => None,
        })
        .map(|(element, path)| (path.subpaths().map(|subpath| regions::flattened(subpath.iter().copied(), tolerance)).collect::<Vec<_>>(), priority(element)))
        .unzip();
    let overlap = |upper: &Line<f64>, lower: &Line<f64>| {
        lower.line_locate_point(&upper.start_point()).zip(lower.line_locate_point(&upper.end_point())).map(|(start, end)| cmp::minmax_by(start, end, f64::total_cmp)).filter(|&[start, end]| {
            (end - start) * Euclidean.length(lower) > grid && [start, end].into_iter().all(|ratio| Euclidean.distance(&lower.point_at_ratio_from_start(&Euclidean, ratio), upper) <= grid)
        })
    };
    let tree = RTree::bulk_load(
        lines
            .iter()
            .enumerate()
            .flat_map(|(stroke, subpaths)| {
                subpaths.iter().enumerate().flat_map(move |(subpath, segments)| {
                    segments.lines().enumerate().filter(|(_, line)| line.start != line.end).map(move |(segment, line)| {
                        let [start, end] = [line.start, line.end].map(|Coord { x, y }| [x, y]);
                        GeomWithData::new(rstar::primitives::Line::new(start, end), [stroke, subpath, segment])
                    })
                })
            })
            .collect(),
    );
    let geometry = |line: &rstar::primitives::Line<[f64; 2]>| Line::new(line.from, line.to);
    let removed = tree
        .iter()
        .filter_map(|lower| {
            let key = lower.data;
            let line = geometry(lower.geom());
            let bounds = lower.envelope();
            let reach = AABB::from_corners(bounds.lower().map(|coordinate| (coordinate - grid).max(f64::MIN)), bounds.upper().map(|coordinate| (coordinate + grid).min(f64::MAX)));
            let covered = tree
                .locate_in_envelope_intersecting(reach)
                .filter_map(|upper| {
                    let candidate = upper.data;
                    ranks[key[0]].cmp(&ranks[candidate[0]]).then(candidate.cmp(&key)).is_lt().then(|| overlap(&geometry(upper.geom()), &line)).flatten()
                })
                .sorted_unstable_by(|[left, _], [right, _]| left.total_cmp(right))
                .collect::<Vec<_>>();
            (!covered.is_empty()).then_some((key, covered))
        })
        .collect::<BTreeMap<_, _>>();
    let touched = |stroke: usize, subpaths: RangeInclusive<usize>| removed.range([stroke, *subpaths.start(), 0]..=[stroke, *subpaths.end(), usize::MAX]).next();
    let kept = |stroke: usize, subpath: usize, segments: &LineString<f64>| {
        rebuilt(
            segments.lines().enumerate().flat_map(|(segment, line)| {
                iter::chain(removed.get(&[stroke, subpath, segment]).into_iter().flatten().copied(), iter::once([1.0_f64, 1.0_f64]))
                    .scan(0.0_f64, |reach, [start, end]| {
                        let gap = (*reach, start);
                        *reach = reach.max(end);
                        Some(gap)
                    })
                    .filter(|&(start, end)| start < end)
                    .map(move |(start, end)| Line::new(line.point_at_ratio_from_start(&Euclidean, start), line.point_at_ratio_from_start(&Euclidean, end)))
            }),
            tolerance,
        )
        .into_elements()
    };
    let reworked = |stroke: usize, path: Path| match touched(stroke, usize::MIN..=usize::MAX) {
        None => Ok(Some(path)),
        Some(_) => Path::try_new(
            path.subpaths()
                .zip(&lines[stroke])
                .enumerate()
                .flat_map(|(subpath, (original, segments))| match touched(stroke, subpath..=subpath) {
                    Some(_) => Either::Left(kept(stroke, subpath, segments).into_iter()),
                    None => Either::Right(original.iter().copied()),
                })
                .collect::<BezPath>(),
        )
        .map(|remaining| Some(remaining).filter(|remaining| !remaining.is_empty()))
        .map_err(LineworkError::from),
    };
    let mut indices = 0..lines.len();
    pruned(elements.into(), &mut |path| match indices.next() {
        Some(index) => reworked(index, path),
        None => Ok(Some(path)),
    })
}

#[must_use]
pub fn chain(segments: impl IntoIterator<Item = PathSeg>, tolerance: StrictlyPositiveFinite) -> Vec<BezPath> {
    chains(segments.into_iter().map(|segment| (segment, ())), tolerance, |(), ()| ()).into_iter().map(|(path, ())| path).collect()
}

pub(crate) fn chains<M>(segments: impl IntoIterator<Item = (PathSeg, M)>, tolerance: StrictlyPositiveFinite, combine: impl Fn(M, M) -> M) -> Vec<(BezPath, M)>
where M: Copy {
    let segments = segments.into_iter().filter_map(|(segment, value)| crate::paths::tangents(&segment).map(|tangents| (segment, tangents, value))).collect::<Vec<_>>();
    let vertex = |point: kurbo::Point| [point.x, point.y];
    let tree = RTree::bulk_load(
        segments.iter().enumerate().flat_map(|(index, &(segment, ..))| [GeomWithData::new(vertex(segment.start()), (index, 0)), GeomWithData::new(vertex(segment.end()), (index, 1))]).collect(),
    );
    let reach = tolerance.get().powi(2);
    let free = vec![Cell::new(true); segments.len()];
    let oriented = |(index, direction): (usize, usize)| {
        let (segment, (start, end), value) = segments[index];
        let (incoming, outgoing) = [(start, end), (-end, -start)][direction];
        ([segment, segment.reverse()][direction], incoming, outgoing, value)
    };
    let next = |link| {
        let (segment, _, incoming, _) = oriented(link);
        let end = vertex(segment.end());
        tree.locate_within_distance(end, reach)
            .filter(|hit| free[hit.data.0].get())
            .map(|hit| (crate::paths::deflection(incoming, oriented(hit.data).1).get::<radian>(), hit))
            .min_by(|(left, near), (right, far)| left.total_cmp(right).then_with(|| near.distance_2(&end).total_cmp(&far.distance_2(&end))).then(near.data.cmp(&far.data)))
            .inspect(|(_, hit)| free[hit.data.0].set(false))
            .map(|(_, hit)| hit.data)
    };
    (0..segments.len())
        .filter(|&seed| free[seed].replace(false))
        .map(|seed| {
            let first = (seed, 0);
            let forward = iter::successors(Some(first), |&link| next(link)).map(oriented).collect::<Vec<_>>();
            let backward = iter::successors(next((seed, 1)), |&link| next(link)).map(oriented).collect::<Vec<_>>();
            let origin = backward.last().map_or_else(|| oriented(first).0.start(), |(segment, ..)| segment.end());
            let closed = backward.len() + forward.len() > 1 && forward.last().is_some_and(|(segment, ..)| segment.end().distance(origin) <= tolerance.get());
            let run = backward.iter().rev().map(|&(segment, _, _, value)| (segment.reverse(), value)).chain(forward.iter().map(|&(segment, _, _, value)| (segment, value)));
            let path = iter::once(PathEl::MoveTo(origin)).chain(run.clone().map(|(segment, _)| segment.as_path_el())).chain(closed.then_some(PathEl::ClosePath)).collect();
            (path, run.map(|(_, value)| value).reduce(&combine).unwrap_or(segments[seed].2))
        })
        .collect()
}

fn rebuilt(lines: impl IntoIterator<Item = Line<f64>>, tolerance: StrictlyPositiveFinite) -> BezPath {
    chain(lines.into_iter().map(|Line { start, end }| PathSeg::Line(kurbo::Line::new(start.x_y(), end.x_y()))), tolerance)
        .into_iter()
        .filter(|path| path.perimeter(tolerance.get()) > tolerance.get())
        .flatten()
        .collect()
}
