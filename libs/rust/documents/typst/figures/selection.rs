use core::ops::Range;

use itertools::{Either, Itertools as _};
use kurbo::{BezPath, DEFAULT_ACCURACY, Line, ParamCurve as _, ParamCurveNearest as _, PathSeg, Shape as _, segments};
use rstar::primitives::{CachedEnvelope, GeomWithData};
use rstar::{AABB, Envelope as _, PointDistance, RTree, RTreeObject};
use typst::layout::{Abs, FrameItem, Point, Size};

use crate::layout::curve::{contains, elements};
use crate::layout::frame::geometry::{coordinates, kurbo_point};
use super::path::{Hit, Trace};
use super::{Plot, Series};

// --- [PICKING] -------------------------------------------------------------------------

pub(super) fn viewport(size: Size) -> AABB<[f64; 2]> {
    AABB::from_corners([0.0; 2], coordinates(size.to_point()))
}

impl<X, Y> Plot<X, Y> {
    #[must_use]
    pub fn pick(&self, marks: &[(Point, FrameItem)], point: Point) -> Option<usize> {
        viewport(self.size).contains_point(&coordinates(point)).then_some(())?;
        marks.iter().rposition(|(offset, item)| match item {
            FrameItem::Shape(shape, _) => contains(shape, point - *offset),
            _ => false,
        })
    }
}

impl<T, const N: usize> Series<T, N> {
    #[must_use]
    pub fn nearest(&self, point: Point) -> Option<(&T, Point)> {
        let query = self.query(point)?;
        let samples = self.samples.get_or_init(|| {
            RTree::bulk_load(self.records.iter().enumerate()
                .flat_map(|(row, (_, points))| points.iter().enumerate().filter_map(move |(anchor, &point)| {
                    Some(GeomWithData::new(self.query(point?)?, [row, anchor]))
                })).collect())
        });
        let [row, anchor] = samples.nearest_neighbors(&query).into_iter().map(|entry| entry.data).min()?;
        let (record, points) = &self.records[row];
        Some((record, points[anchor]?))
    }

    fn query(&self, point: Point) -> Option<[f64; 2]> {
        let position = coordinates(point);
        self.viewport.contains_point(&position).then_some(position)
    }
}

impl<'a, T, const N: usize> Trace<'a, T, N> {
    #[must_use]
    pub fn nearest_edge(&self, point: Point) -> Option<Hit<'a, T>> {
        let query = self.series.query(point)?;
        let edges = self.edges.get_or_init(|| index(&self.curve, self.series.viewport));
        let edge = edges.nearest_neighbors(&query).into_iter().min_by_key(|edge| (self.sources[edge.command], edge.command))?;
        let t = edge.path.nearest(kurbo_point(point), DEFAULT_ACCURACY).t;
        let position = edge.path.eval(t);
        Some(Hit {
            sources: self.sources[edge.command].map(|[row, anchor]| (&self.series.records[row].0, anchor)),
            position: Point::new(Abs::pt(position.x), Abs::pt(position.y)),
            command: edge.command,
            t: edge.range.start + t * (edge.range.end - edge.range.start),
        })
    }
}

// --- [VISIBLE SEGMENTS] ----------------------------------------------------------------

#[derive(Debug)]
pub(super) struct Segment {
    path: PathSeg,
    command: usize,
    range: Range<f64>,
}

impl RTreeObject for Segment {
    type Envelope = AABB<[f64; 2]>;

    fn envelope(&self) -> Self::Envelope {
        let bounds = self.path.bounding_box();
        AABB::from_corners([bounds.x0, bounds.y0], [bounds.x1, bounds.y1])
    }
}

impl PointDistance for Segment {
    fn distance_2(&self, &[x, y]: &[f64; 2]) -> f64 {
        self.path.nearest((x, y).into(), DEFAULT_ACCURACY).distance_sq
    }
}

fn index(curve: &typst::visualize::Curve, viewport: AABB<[f64; 2]>) -> RTree<CachedEnvelope<Segment>> {
    let [left, top] = viewport.lower();
    let [right, bottom] = viewport.upper();
    let border = [(left, top), (right, top), (right, bottom), (left, bottom)].into_iter().circular_tuple_windows().map(|(a, b)| Line::new(a, b));
    let native: BezPath = elements(curve, kurbo_point).collect();
    let paths = native.subpaths().scan(1, |offset, run| {
        let commands = *offset..;
        *offset += run.len();
        Some(commands.zip(segments(run.iter().copied())))
    }).flatten();
    let visible = paths.filter(|(_, path)| !matches!(path, PathSeg::Line(line) if line.p0 == line.p1)).flat_map(|(command, path)| {
        let whole = CachedEnvelope::new(Segment { path, command, range: 0.0..1.0 });
        let bounds = whole.envelope();
        match viewport.contains_envelope(&bounds) {
            true => Either::Left(Some(whole).into_iter()),
            false if !viewport.intersects(&bounds) => Either::Left(None.into_iter()),
            false => {
                let cuts = border.clone().flat_map(|line| path.intersect_line(line))
                    .map(|hit| hit.segment_t).filter(|&t| t > 0.0 && t < 1.0);
                Either::Right([0.0, 1.0].into_iter().chain(cuts).sorted_by(f64::total_cmp).dedup().tuple_windows()
                    .filter_map(move |(start, end)| {
                        let middle = path.eval(f64::midpoint(start, end));
                        viewport.contains_point(&[middle.x, middle.y]).then_some(())?;
                        let range = start..end;
                        Some(CachedEnvelope::new(Segment { path: path.subsegment(range.clone()), command, range }))
                    }))
            }
        }
    });
    RTree::bulk_load(visible.collect())
}
