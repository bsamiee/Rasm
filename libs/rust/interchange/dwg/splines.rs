use core::{array, iter};

use itertools::Itertools as _;
use kurbo::{BezPath, Line, ParamCurveNearest as _, PathEl, Point};

use crate::curves::NOISE;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn nurbs(degree: usize, control: &(impl ExactSizeIterator<Item = (Point, f64)> + Clone), knots: &[f64], tolerance: f64) -> Option<BezPath> {
    fn polynomial(mut poles: impl ExactSizeIterator<Item = Point>) -> Option<PathEl> {
        match poles.len() {
            1 => Some(PathEl::LineTo(poles.next()?)),
            2 => Some(PathEl::QuadTo(poles.next()?, poles.next()?)),
            3 => Some(PathEl::CurveTo(poles.next()?, poles.next()?, poles.next()?)),
            _ => None,
        }
    }

    fn cartesian(&[x, y, weight]: &[f128; 3]) -> Point { Point::new((x / weight).cast::<f64>(), (y / weight).cast::<f64>()) }

    #[stacksafe::stacksafe]
    fn subdivided(path: &mut BezPath, piece: &[[f128; 3]], rational: bool, tolerance: f64) -> Option<()> {
        let approximated = || {
            let (start, end) = piece.first().zip(piece.last()).map(|(first, last)| (cartesian(first), cartesian(last)))?;
            let mut controls = piece.iter().map(cartesian);
            let scale = controls.clone().map(|point| point.x.abs().max(point.y.abs())).fold(tolerance, f64::max);
            let normalized = |point: Point| Point::new(point.x / scale, point.y / scale);
            let chord = Line::new(normalized(start), normalized(end));
            let reach = (tolerance / scale).max(NOISE);
            controls.all(|point| chord.nearest(normalized(point), 0.0).distance_sq <= reach * reach).then_some(PathEl::LineTo(end))
        };
        let midpoint = |low: [f128; 3], high: [f128; 3]| array::from_fn(|axis| low[axis].midpoint(high[axis]));
        match (!rational).then(|| polynomial(piece[1..].iter().map(cartesian))).flatten().or_else(approximated) {
            Some(element) => path.push(element),
            None => {
                let mut halves = Vec::with_capacity(2 * piece.len());
                halves.extend_from_slice(piece);
                (0..piece.len()).rev().for_each(|remaining| {
                    halves.push(halves[0]);
                    (0..remaining).for_each(|index| halves[index] = midpoint(halves[index], halves[index + 1]));
                });
                let (right, left) = halves.split_at(piece.len());
                (left != piece && right != piece).then_some(())?;
                subdivided(path, left, rational, tolerance)?;
                subdivided(path, right, rational, tolerance)?;
            }
        }
        Some(())
    }

    let count = control.len();
    let width = degree.checked_add(1)?;
    let valid = degree > 0
        && count >= width
        && knots.len() == count.checked_add(width)?
        && control.clone().all(|(vertex, weight)| vertex.is_finite() && weight.is_finite() && weight > 0.0)
        && knots.iter().all(|knot| knot.is_finite())
        && knots.is_sorted();
    let domain = knots.get(degree..=count).filter(|_| valid)?;
    let rational = !control.clone().map(|(_, weight)| weight).all_equal();

    let clamped = |span: &[f64], low, high| matches!(span, [first, .., last] if *first >= low && *last <= high);
    let blended = |first: [f128; 3], second: [f128; 3], [left, at, right]: [f64; 3]| {
        let [left, at, right] = [left, at, right].map(f128::from);
        let (before, after) = ((right - at) / (right - left), (at - left) / (right - left));
        array::from_fn(|axis| first[axis].mul_add_relaxed(before, second[axis] * after))
    };
    let pole = |work: &mut Vec<[f128; 3]>, points: &[[f128; 3]], span_knots: &[f64], [low, high]: [f64; 2], pole: usize| {
        work.clear();
        work.extend_from_slice(points);
        let arguments = iter::repeat_n(low, degree - pole).chain(iter::repeat_n(high, pole));
        arguments.enumerate().for_each(|(step, argument)| {
            (0..degree - step).for_each(|index| {
                work[index] = blended(work[index], work[index + 1], [span_knots[index + step], argument, span_knots[index + degree]]);
            });
        });
        work[0]
    };
    let extract = |piece: &mut Vec<_>, work: &mut Vec<_>, local_points: &[_], local_knots: &[_], bounds| {
        piece.clear();
        piece.extend((0..=degree).map(|index| pole(work, local_points, local_knots, bounds, index)));
    };

    let converted = || {
        let points = control
            .clone()
            .map(|(vertex, weight)| {
                let weight = f128::from(weight);
                [f128::from(vertex.x) * weight, f128::from(vertex.y) * weight, weight]
            })
            .collect::<Vec<_>>();
        let mut path = BezPath::with_capacity(domain.len());
        let mut piece = Vec::new();
        let mut work = Vec::new();
        domain.array_windows().zip(points.windows(width).zip(knots[1..].windows(2 * degree))).filter(|(span, _)| span[0] < span[1]).try_for_each(|(&[low, high], (local_points, local_knots))| {
            let poles = match local_knots {
                interval if clamped(interval, low, high) => local_points,
                interval => {
                    extract(&mut piece, &mut work, local_points, interval, [low, high]);
                    piece.as_slice()
                }
            };
            let start = cartesian(&poles[0]);
            (!path.current_position().is_some_and(|end| end.distance(start) <= tolerance)).then(|| path.move_to(start));
            subdivided(&mut path, poles, rational, tolerance)
        })?;
        (!matches!(path.elements(), [] | [PathEl::MoveTo(_)])).then_some(path)
    };

    match *domain {
        [low, high] if low < high && !rational && clamped(knots, low, high) => {
            let mut points = control.clone().map(|(point, _)| point);
            let first = points.next()?;
            polynomial(points).map(|element| [PathEl::MoveTo(first), element].into_iter().collect())
        }
        _ => None,
    }
    .or_else(converted)
}
