use core::f64::consts::TAU;
use std::sync::OnceLock;

use itertools::Itertools as _;
use kurbo::{Arc, BezPath, DEFAULT_ACCURACY, ParamCurve as _, PathEl};
use rstar::RTree;
use rstar::primitives::CachedEnvelope;
use typst::layout::Point;
use typst::visualize::Curve;
use zink_d3::path::PathContext;
use zink_d3::shape;

use super::Series;
use super::selection::Segment;
use crate::layout::curve::curve;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DRAWING]

#[derive(Debug, Default)]
pub struct Path(BezPath);

impl Path {
    #[must_use]
    pub fn draw(generate: impl FnOnce(&mut Self)) -> Curve {
        let mut path = Self::default();
        generate(&mut path);
        curve(path.0)
    }
}

impl PathContext for Path {
    fn move_to(&mut self, x: f64, y: f64) { self.0.move_to((x, y)); }

    fn line_to(&mut self, x: f64, y: f64) { self.0.line_to((x, y)); }

    fn quadratic_curve_to(&mut self, x1: f64, y1: f64, x: f64, y: f64) { self.0.quad_to((x1, y1), (x, y)); }

    fn bezier_curve_to(&mut self, x1: f64, y1: f64, x2: f64, y2: f64, x: f64, y: f64) { self.0.curve_to((x1, y1), (x2, y2), (x, y)); }

    fn close_path(&mut self) { self.0.close_path(); }

    fn arc(&mut self, x: f64, y: f64, r: f64, start: f64, end: f64, anticlockwise: bool) {
        let sweep = match end - start {
            angle if anticlockwise && angle > 0.0 => angle.rem_euclid(TAU) - TAU,
            angle if anticlockwise => angle.max(-TAU),
            angle if angle < 0.0 => TAU - (-angle).rem_euclid(TAU),
            angle => angle.min(TAU),
        };
        let arc = Arc::new((x, y), (r, r), start, sweep, 0.0);
        let origin = arc.start();
        match self.0.current_position() {
            None => self.0.move_to(origin),
            Some(from) if from.distance(origin) > DEFAULT_ACCURACY => self.0.line_to(origin),
            Some(_) => {}
        }
        self.0.extend((r > 0.0 && r.is_finite()).then(|| arc.append_iter(DEFAULT_ACCURACY)).into_iter().flatten());
    }
}

// --- [SERIES_GEOMETRY]

#[derive(Debug)]
pub struct Trace<'data, T, const N: usize> {
    pub mut(self) curve: Curve,
    pub(super) series: &'data Series<T, N>,
    pub(super) sources: Vec<[[usize; 2]; 2]>,
    pub(super) edges: OnceLock<RTree<CachedEnvelope<Segment>>>,
}

#[derive(Debug, Clone, Copy)]
pub struct Hit<'data, T> {
    pub sources: [(&'data T, usize); 2],
    pub position: Point,
    pub command: usize,
    pub parameter: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<T> Series<T, 1> {
    #[must_use]
    pub fn line(&self, interpolation: shape::Curve) -> Trace<'_, T, 1> { trace(self, self.ranges().flat_map(|run| side(self, interpolation, 0, run))) }
}

impl<T> Series<T, 2> {
    #[must_use]
    pub fn band(&self, interpolation: shape::Curve) -> Trace<'_, T, 2> {
        let interpolation = match interpolation {
            shape::Curve::Bundle { .. } => shape::Curve::Basis,
            other => other,
        };
        let closed = matches!(interpolation, shape::Curve::LinearClosed | shape::Curve::BasisClosed | shape::Curve::CardinalClosed { .. } | shape::Curve::CatmullRomClosed { .. });
        let reverse = match interpolation {
            shape::Curve::StepBefore => shape::Curve::StepAfter,
            shape::Curve::StepAfter => shape::Curve::StepBefore,
            other => other,
        };
        trace(
            self,
            self.ranges().flat_map(|run| {
                let mut top = side(self, interpolation, 0, run.clone()).peekable();
                let mut base = side(self, reverse, 1, run.rev()).peekable();
                let bridge = match (closed, top.peek(), base.peek()) {
                    (false, Some((_, start)), Some((_, end))) => Some((PathEl::ClosePath, [end[0], start[0]])),
                    _ => None,
                };
                let second = base.map(move |(element, indices)| match (bridge, element) {
                    (Some(_), PathEl::MoveTo(point)) => (PathEl::LineTo(point), [[indices[0][0], 0], indices[0]]),
                    _ => (element, indices),
                });
                top.chain(second).filter(move |(el, _)| closed || !matches!(el, PathEl::ClosePath)).chain(bridge)
            }),
        )
    }
}

fn trace<T, const N: usize>(series: &Series<T, N>, commands: impl Iterator<Item = (PathEl, [[usize; 2]; 2])>) -> Trace<'_, T, N> {
    let (elements, sources): (Vec<_>, _) = commands.unzip();
    Trace { curve: curve(elements), series, sources, edges: OnceLock::new() }
}

fn side<T, const N: usize>(series: &Series<T, N>, interpolation: shape::Curve, anchor: usize, run: impl Iterator<Item = usize>) -> impl Iterator<Item = (PathEl, [[usize; 2]; 2])> {
    let monotone = matches!(interpolation, shape::Curve::MonotoneX | shape::Curve::MonotoneY);
    let points = run
        .filter_map(|row| Some(([row, row], series.records[row].1[anchor]?)))
        .coalesce(|left, right| match (left, right) {
            (([first, _], from), ([_, last], to)) if monotone && from == to => Ok(([first, last], from)),
            _ => Err((left, right)),
        })
        .collect::<Vec<_>>();
    let mut path = Path::default();
    shape::line().curve(interpolation).draw(points.iter().map(|(_, point)| (point.x.to_pt(), point.y.to_pt())), &mut path);
    path.0.into_iter().enumerate().map(move |(command, element)| {
        let last = points.len() - 1;
        let index = command.saturating_sub(1);
        let start = match interpolation {
            shape::Curve::BasisOpen | shape::Curve::CardinalOpen { .. } | shape::Curve::CatmullRomOpen { .. } => index + 1,
            shape::Curve::BasisClosed | shape::Curve::CardinalClosed { .. } | shape::Curve::CatmullRomClosed { .. } => (index + 1) % points.len(),
            shape::Curve::Step | shape::Curve::StepBefore | shape::Curve::StepAfter => (index / 2).min(last.saturating_sub(1)),
            shape::Curve::Basis | shape::Curve::Bundle { .. } => index.saturating_sub(1).min(last.saturating_sub(1)),
            _ => index,
        };
        let records = match element {
            PathEl::MoveTo(_) => [points[start].0[0]; 2],
            _ => [points[start].0[1], points[(start + 1) % points.len()].0[0]],
        };
        (element, records.map(|row| [row, anchor]))
    })
}
