use core::iter;
use core::ops::Range;

use itertools::{Either, Itertools as _};
use kurbo::{BezPath, DEFAULT_ACCURACY, Line, ParamCurve as _, ParamCurveNearest as _, PathSeg, Shape as _, segments};
use rstar::primitives::CachedEnvelope;
use rstar::{AABB, Envelope as _, PointDistance, RTree, RTreeObject};
use typst::layout::{Abs, Point, Size};

use super::path::{Hit, Trace};
use crate::layout::curve::elements;
use crate::layout::geometry::{coordinates, kurbo_point};

// --- [TYPES] ---------------------------------------------------------------------------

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
    fn distance_2(&self, &[x, y]: &[f64; 2]) -> f64 { self.path.nearest(kurbo::Point::new(x, y), DEFAULT_ACCURACY).distance_sq }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn viewport(size: Size) -> AABB<[f64; 2]> { AABB::from_corners([0.0; 2], coordinates(size.to_point())) }

impl<'data, T, const N: usize> Trace<'data, T, N> {
    #[must_use]
    pub fn nearest_edge(&self, point: Point) -> Option<Hit<'data, T>> {
        let query = self.series.query(point)?;
        let edges = self.edges.get_or_init(|| index(&self.curve, self.series.viewport));
        let edge = edges.nearest_neighbors(&query).into_iter().min_by_key(|edge| (self.sources[edge.command], edge.command))?;
        let parameter = edge.path.nearest(kurbo_point(point), DEFAULT_ACCURACY).t;
        let position = edge.path.eval(parameter);
        Some(Hit {
            sources: self.sources[edge.command].map(|[row, anchor]| (&self.series.records[row].0, anchor)),
            position: Point::new(Abs::pt(position.x), Abs::pt(position.y)),
            command: edge.command,
            parameter: parameter.mul_add(edge.range.end - edge.range.start, edge.range.start),
        })
    }
}

fn index(curve: &typst::visualize::Curve, viewport: AABB<[f64; 2]>) -> RTree<CachedEnvelope<Segment>> {
    let [left, top] = viewport.lower();
    let [right, bottom] = viewport.upper();
    let border = [(left, top), (right, top), (right, bottom), (left, bottom)].into_iter().circular_tuple_windows().map(|(start, end)| Line::new(start, end));
    let native: BezPath = elements(curve, kurbo_point).collect();
    let paths = native
        .subpaths()
        .filter_map(|run| {
            let commands = native.elements().subslice_range(run)?;
            Some((commands.start + 1..commands.end).zip(segments(run.iter().copied())))
        })
        .flatten();
    let visible = paths.filter(|(_, path)| !matches!(path, PathSeg::Line(line) if line.p0 == line.p1)).flat_map(|(command, path)| {
        let whole = CachedEnvelope::new(Segment { path, command, range: 0.0..1.0 });
        let bounds = whole.envelope();
        match viewport.contains_envelope(&bounds) {
            true => Either::Left(Some(whole).into_iter()),
            false if !viewport.intersects(&bounds) => Either::Left(None.into_iter()),
            false => {
                let cuts = border.clone().flat_map(|line| path.intersect_line(line)).map(|hit| hit.segment_t).filter(|&position| position > 0.0 && position < 1.0);
                Either::Right(iter::chain([0.0, 1.0], cuts).sorted_by(f64::total_cmp).dedup().tuple_windows().filter_map(move |(start, end)| {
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
