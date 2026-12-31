use core::cell::Cell;
use core::ops::RangeInclusive;
use core::{cmp, iter};
use std::collections::BTreeMap;
use std::sync::OnceLock;

use itertools::{Either, Itertools as _};
use kurbo::{BezPath, Line, ParamCurve as _, ParamCurveNearest as _, PathEl, PathSeg, Point, Rect, Shape as _};
use linesweeper::BinaryOp;
use nonempty_collections::NEVec;
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _, walk_tree_prefix};
use rstar::primitives::GeomWithData;
use rstar::{AABB, PointDistance as _, RTree, RTreeObject as _};
use stacksafe::StackSafe;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::radian;
use validated::Validated;

use crate::regions::{LinearRegion, Region};
use crate::{Element, LineworkError, Path, Side, paths, regions};

// --- [TYPES] ---------------------------------------------------------------------------

struct Mask<'region> {
    region: &'region Region,
    keep: Side,
    tolerance: StrictlyPositiveFinite,

    bounds: Rect,
    linear: OnceLock<LinearRegion>,
}

impl Mask<'_> {
    #[stacksafe::stacksafe]
    fn paint(&self, elements: StackSafe<Vec<Element>>, masked: bool) -> Result<Vec<Element>, NEVec<LineworkError>> {
        let maskable = |element: &Element| match element {
            Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } => (!masked).then_some(self.keep),
            Element::Stroke { .. } | Element::Fill { .. } | Element::Hatch { .. } | Element::Clip { .. } => None,
        };
        let painted = |side: Side, grouped: Vec<Element>| Element::Clip { region: self.region.clone(), keep: side, elements: grouped.into() };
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
                        Element::Stroke { path, pen, linetype } => self.stroke(path).map(|rest| rest.map(|trimmed| Element::Stroke { path: trimmed, pen, linetype })).map_err(NEVec::from),
                        Element::Fill { region, color, opacity } => self.area(region).map(|rest| rest.map(|trimmed| Element::Fill { region: trimmed, color, opacity })).map_err(NEVec::from),
                        Element::Hatch { region: shape, pattern, placement, pen } =>
                            self.area(shape).map(|rest| rest.map(|region| Element::Hatch { region, pattern, placement, pen })).map_err(NEVec::from),
                        Element::Clip { region: mask, keep: side, elements: grouped } => self
                            .paint(grouped, masked || (side == self.keep && mask == *self.region))
                            .map(|inner| (!inner.is_empty()).then_some(Element::Clip { region: mask, keep: side, elements: inner.into() })),
                        element @ (Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. }) => Ok(Some(element)),
                    };
                    outcome.map_err(LineworkError::element(index)).transpose()
                }
            })
            .collect::<Validated<Vec<_>, _>>()
            .ok()
    }

    fn stroke(&self, path: Path) -> Result<Option<Path>, LineworkError> {
        let clipped = |subpath: &[PathEl]| match (self.bounds.overlaps(subpath.bounding_box()), self.keep) {
            (true, side) => {
                let original = paths::polyline(subpath, self.tolerance);
                let remaining = self.linear.get_or_init(|| self.region.linearized(self.tolerance)).clip(&original, side);
                let lines = remaining.iter().flat_map(|line| line.array_windows().copied().map(line_between));
                match &remaining {
                    deref!([]) => Some(Vec::new()),
                    _ if original.array_windows().copied().map(|ends| line_between(ends).length()).sum::<f64>() - lines.clone().map(Line::length).sum::<f64>() <= self.tolerance.get() => None,
                    _ => Some(rebuilt(lines, self.tolerance).into_elements()),
                }
            }
            (false, Side::Outside) => None,
            (false, Side::Inside) => Some(Vec::new()),
        };
        let mut subpaths = path.subpaths().enumerate();
        let changed = subpaths.find_map(|(index, subpath)| clipped(subpath).map(|replacement| (index, replacement)));
        let reworked = changed.map(|(index, replacement)| {
            let prefix = path.subpaths().take(index).flatten().copied();
            let suffix = subpaths.flat_map(|(_, subpath)| match clipped(subpath) {
                Some(pieces) => Either::Left(pieces.into_iter()),
                None => Either::Right(subpath.iter().copied()),
            });
            Path::try_new(prefix.chain(replacement).chain(suffix).collect())
        });
        Ok(Some(reworked.transpose()?.unwrap_or(path)).filter(|remaining| !remaining.is_empty()))
    }

    fn area(&self, shape: Region) -> Result<Option<Region>, LineworkError> {
        let op = match self.keep {
            Side::Inside => BinaryOp::Intersection,
            Side::Outside => BinaryOp::Difference,
        };
        match (shape.contours.as_ref(), self.bounds.overlaps(shape.bounding_box()), op) {
            ([], ..) | ([_, ..], false, BinaryOp::Intersection) => Ok(None),
            ([_, ..], false, _) => Ok(Some(shape)),
            ([_, ..], true, _) => regions::boolean(&shape, [self.region], op, self.tolerance).map(|remaining| Some(remaining).filter(|remaining| !remaining.contours.is_empty())),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELEMENTS]

#[stacksafe::stacksafe]
pub fn clip(elements: impl Into<StackSafe<Vec<Element>>>, region: &Region, keep: Side, tolerance: StrictlyPositiveFinite) -> Result<Vec<Element>, NEVec<LineworkError>> {
    let elements = elements.into();
    match (region.contours.as_ref(), keep) {
        ([], Side::Inside) => Ok(Vec::new()),
        ([], Side::Outside) => Ok(elements.into_inner()),
        ([_, ..], Side::Inside | Side::Outside) => Mask { region, keep, tolerance, bounds: region.bounding_box(), linear: OnceLock::new() }.paint(elements, false),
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
        .map(|(element, path)| (path.subpaths().map(|subpath| paths::polyline(subpath, tolerance)).collect::<Vec<_>>(), priority(element)))
        .unzip();

    let overlap = |upper: Line, lower: Line| {
        let [start, end] = [upper.p0, upper.p1].map(|point| lower.nearest(point, 0.0).t);
        let span @ [start, end] = cmp::minmax_by(start, end, f64::total_cmp);
        ((end - start) * lower.length() > grid
            && span.into_iter().all(|ratio| {
                let point = lower.eval(ratio);
                point.distance(upper.eval(upper.nearest(point, 0.0).t)) <= grid
            }))
        .then_some(span)
    };
    let tree = RTree::bulk_load(
        lines
            .iter()
            .enumerate()
            .flat_map(|(stroke, subpaths)| {
                subpaths.iter().enumerate().flat_map(move |(subpath, segments)| {
                    segments
                        .array_windows()
                        .copied()
                        .enumerate()
                        .filter(|(_, ends)| {
                            let Line { p0, p1 } = line_between(*ends);
                            p0 != p1
                        })
                        .map(move |(segment, [start, end])| GeomWithData::new(rstar::primitives::Line::new(start, end), [stroke, subpath, segment]))
                })
            })
            .collect(),
    );
    let geometry = |line: &rstar::primitives::Line<[f64; 2]>| line_between([line.from, line.to]);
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
                    ranks[key[0]].cmp(&ranks[candidate[0]]).then(candidate.cmp(&key)).is_lt().then(|| overlap(geometry(upper.geom()), line)).flatten()
                })
                .sorted_unstable_by(|[left, _], [right, _]| left.total_cmp(right))
                .collect::<Vec<_>>();
            (!covered.is_empty()).then_some((key, covered))
        })
        .collect::<BTreeMap<_, _>>();

    let touched = |stroke: usize, subpaths: RangeInclusive<usize>| removed.range([stroke, *subpaths.start(), 0]..=[stroke, *subpaths.end(), usize::MAX]).next();
    let kept = |stroke: usize, subpath: usize, polyline: &[[f64; 2]]| {
        rebuilt(
            polyline.array_windows().copied().map(line_between).enumerate().flat_map(|(segment, line)| {
                iter::chain(removed.get(&[stroke, subpath, segment]).into_iter().flatten().copied(), iter::once([1.0_f64, 1.0_f64]))
                    .scan(0.0_f64, |reach, [start, end]| {
                        let gap = (*reach, start);
                        *reach = reach.max(end);
                        Some(gap)
                    })
                    .filter(|&(start, end)| start < end)
                    .map(move |(start, end)| line.subsegment(start..end))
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

// --- [SEGMENTS]

#[must_use]
pub fn chain(segments: impl IntoIterator<Item = PathSeg>, tolerance: StrictlyPositiveFinite) -> Vec<BezPath> {
    chains(segments.into_iter().map(|segment| (segment, ())), tolerance, |(), ()| ()).into_iter().map(|(path, ())| path).collect()
}

pub(crate) fn chains<M>(segments: impl IntoIterator<Item = (PathSeg, M)>, tolerance: StrictlyPositiveFinite, combine: impl Fn(M, M) -> M) -> Vec<(BezPath, M)>
where M: Copy {
    let segments = segments.into_iter().filter_map(|(segment, value)| paths::tangents(&segment).map(|tangents| (segment, tangents, value))).collect::<Vec<_>>();
    let vertex = |point: Point| [point.x, point.y];
    let tree = RTree::bulk_load(
        segments.iter().enumerate().flat_map(|(index, &(segment, ..))| [GeomWithData::new(vertex(segment.start()), (index, false)), GeomWithData::new(vertex(segment.end()), (index, true))]).collect(),
    );
    let reach = tolerance.get().powi(2);

    let free = vec![Cell::new(true); segments.len()];
    let oriented = |(index, reversed): (usize, bool)| match segments[index] {
        (segment, (start, end), value) if reversed => (segment.reverse(), -end, -start, value),
        (segment, (start, end), value) => (segment, start, end, value),
    };
    let next = |link| {
        let (segment, _, incoming, _) = oriented(link);
        let end = vertex(segment.end());
        tree.locate_within_distance(end, reach)
            .filter(|hit| free[hit.data.0].get())
            .map(|hit| (paths::deflection(incoming, oriented(hit.data).1).get::<radian>(), hit))
            .min_by(|(left, near), (right, far)| left.total_cmp(right).then_with(|| near.distance_2(&end).total_cmp(&far.distance_2(&end))).then(near.data.cmp(&far.data)))
            .inspect(|(_, hit)| free[hit.data.0].set(false))
            .map(|(_, hit)| hit.data)
    };

    (0..segments.len())
        .filter(|&seed| free[seed].replace(false))
        .map(|seed| {
            let first = (seed, false);
            let forward = iter::successors(Some(first), |&link| next(link)).map(oriented).collect::<Vec<_>>();
            let backward = iter::successors(next((seed, true)), |&link| next(link)).map(oriented).collect::<Vec<_>>();
            let origin = backward.last().map_or_else(|| oriented(first).0.start(), |(segment, ..)| segment.end());
            let closed = backward.len() + forward.len() > 1 && forward.last().is_some_and(|(segment, ..)| segment.end().distance(origin) <= tolerance.get());
            let run = backward.iter().rev().map(|&(segment, _, _, value)| (segment.reverse(), value)).chain(forward.iter().map(|&(segment, _, _, value)| (segment, value)));
            let path = iter::once(PathEl::MoveTo(origin)).chain(run.clone().map(|(segment, _)| segment.as_path_el())).chain(closed.then_some(PathEl::ClosePath)).collect();
            (path, run.map(|(_, value)| value).reduce(&combine).unwrap_or(segments[seed].2))
        })
        .collect()
}

fn rebuilt(lines: impl IntoIterator<Item = Line>, tolerance: StrictlyPositiveFinite) -> BezPath {
    chain(lines.into_iter().map(PathSeg::Line), tolerance).into_iter().filter(|path| path.perimeter(tolerance.get()) > tolerance.get()).flatten().collect()
}

fn line_between([[x0, y0], [x1, y1]]: [[f64; 2]; 2]) -> Line { Line::new(Point::new(x0, y0), Point::new(x1, y1)) }
