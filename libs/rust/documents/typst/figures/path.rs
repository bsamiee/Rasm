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

use crate::layout::curve::curve;
use super::Series;
use super::selection::Segment;

// --- [DRAWING] -------------------------------------------------------------------------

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

    fn bezier_curve_to(&mut self, x1: f64, y1: f64, x2: f64, y2: f64, x: f64, y: f64) {
        self.0.curve_to((x1, y1), (x2, y2), (x, y));
    }

    fn close_path(&mut self) { self.0.close_path(); }

    fn arc(&mut self, x: f64, y: f64, r: f64, start: f64, end: f64, anticlockwise: bool) {
        let direction = match anticlockwise { true => -1.0, false => 1.0 };
        let sweep = match direction * (end - start) {
            angle if angle < 0.0 => TAU - (-angle).rem_euclid(TAU),
            angle => angle.min(TAU),
        };
        let arc = Arc::new((x, y), (r, r), start, sweep * direction, 0.0);
        let origin = arc.start();
        match self.0.current_position() {
            None => self.0.move_to(origin),
            Some(from) if from.distance(origin) > DEFAULT_ACCURACY => self.0.line_to(origin),
            Some(_) => {}
        }
        match r {
            radius if radius > 0.0 && radius.is_finite() => self.0.extend(arc.append_iter(DEFAULT_ACCURACY)),
            _ => {}
        }
    }
}

// --- [SERIES] --------------------------------------------------------------------------

#[derive(Debug)]
pub struct Trace<'a, T, const N: usize> {
    pub mut(self) curve: Curve,
    pub(super) series: &'a Series<T, N>,
    pub(super) sources: Vec<[[usize; 2]; 2]>,
    pub(super) edges: OnceLock<RTree<CachedEnvelope<Segment>>>,
}

#[derive(Debug, Clone, Copy)]
pub struct Hit<'a, T> {
    pub sources: [(&'a T, usize); 2],
    pub position: Point,
    pub command: usize,
    pub t: f64,
}

impl<T> Series<T, 1> {
    #[must_use]
    pub fn line(&self, interpolation: shape::Curve) -> Trace<'_, T, 1> {
        self.trace(self.ranges().flat_map(|run| self.side(interpolation, 0, run)))
    }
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
        self.trace(self.ranges().flat_map(|run| {
            let mut top = self.side(interpolation, 0, run.clone()).peekable();
            let mut base = self.side(reverse, 1, run.rev()).peekable();
            let bridge = match (closed, top.peek(), base.peek()) {
                (false, Some((_, start)), Some((_, end))) => Some((PathEl::ClosePath, [end[0], start[0]])),
                _ => None,
            };
            let second = base.map(move |(element, indices)| match (bridge, element) {
                (Some(_), PathEl::MoveTo(point)) => (PathEl::LineTo(point), [[indices[0][0], 0], indices[0]]),
                _ => (element, indices),
            });
            top.chain(second).filter(move |(el, _)| closed || !matches!(el, PathEl::ClosePath)).chain(bridge)
        }))
    }
}

impl<T, const N: usize> Series<T, N> {
    fn trace(&self, commands: impl Iterator<Item = (PathEl, [[usize; 2]; 2])>) -> Trace<'_, T, N> {
        let (elements, sources): (Vec<_>, _) = commands.unzip();
        Trace { curve: curve(elements), series: self, sources, edges: OnceLock::new() }
    }

    fn side(&self, interpolation: shape::Curve, anchor: usize, run: impl Iterator<Item = usize>) -> impl Iterator<Item = (PathEl, [[usize; 2]; 2])> {
        let monotone = matches!(interpolation, shape::Curve::MonotoneX | shape::Curve::MonotoneY);
        let points = run.filter_map(|row| Some((row, self.records[row].1[anchor]?)))
            .dedup_by(|(_, a), (_, b)| monotone && a == b).collect::<Vec<_>>();
        let mut path = Path::default();
        shape::line().curve(interpolation).draw(points.iter().map(|(_, p)| (p.x.to_pt(), p.y.to_pt())), &mut path);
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
            let end = match element {
                PathEl::MoveTo(_) => start,
                _ => (start + 1) % points.len(),
            };
            (element, [start, end].map(|i| [points[i].0, anchor]))
        })
    }
}
