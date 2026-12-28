use core::iter;
use core::num::NonZero;
use core::ops::Range;
use std::sync::OnceLock;

use itertools::Itertools as _;
use rstar::primitives::GeomWithData;
use rstar::{AABB, Envelope as _, RTree};
use typst::foundations::{Content, Packed, Smart};
use typst::layout::{Abs, Frame, FrameItem, FrameKind, Point, Size, Sizing, TrackSizings};
use typst::model::{TableCell, TableChild, TableElem, TableHeader, TableItem};
use typst::pdf::{TableCellKind, TableHeaderScope};
use typst::visualize::Curve;
use typst_utils::Numeric as _;
use zink_d3::scale::{Continuous, Transform};

use crate::layout::frame::geometry::coordinates;
use crate::layout::{enclose, occupied_bounds};

// --- [MODULES] -------------------------------------------------------------------------

mod axes;
pub mod network;
pub mod path;
mod scales;
mod selection;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Scale {
    type Value;

    fn fraction(&self, value: &Self::Value) -> Option<f64>;
    fn interpolate(&self, fraction: f64) -> Option<Self::Value>;
    fn ticks(&self, intervals: usize) -> Vec<Self::Value>;
}

#[derive(Debug, Clone)]
pub struct Axis<T> {
    pub ruler: Curve,
    pub grid: Curve,
    pub ticks: Vec<(T, Point)>,
    pub labels: Vec<(Point, FrameItem)>,
}

#[derive(Debug, Clone, Copy)]
pub struct Plot<X, Y> {
    pub x: X,
    pub y: Y,
    pub mut(self) size: Size,
}

impl<X: Scale, Y: Scale> Plot<X, Y> {
    #[must_use]
    pub fn new(x: X, y: Y, size: Size) -> Option<Self> { (size.is_finite() && size.min_by_side() > Abs::zero()).then_some(Self { x, y, size }) }

    #[must_use]
    pub fn project(&self, (x, y): (X::Value, Y::Value)) -> Option<Point> {
        let x = self.x.fraction(&x)? * self.size.x.to_raw();
        let y = (1.0 - self.y.fraction(&y)?) * self.size.y.to_raw();
        (x.is_finite() && y.is_finite()).then(|| Point::new(Abs::raw(x), Abs::raw(y)))
    }

    #[must_use]
    pub fn invert(&self, point: Point) -> Option<(X::Value, Y::Value)> { Some((self.x.interpolate(point.x / self.size.x)?, self.y.interpolate(1.0 - point.y / self.size.y)?)) }

    #[must_use]
    pub fn series<T, const N: usize>(&self, mut coordinates: impl FnMut(&T) -> [Option<(X::Value, Y::Value)>; N], records: impl IntoIterator<Item = T>) -> Series<T, N> {
        let records = records
            .into_iter()
            .map(|record| {
                let points = coordinates(&record).map(|pair| pair.and_then(|point| self.project(point)));
                (record, points)
            })
            .collect();
        Series { records, viewport: selection::viewport(self.size), samples: OnceLock::new() }
    }

    #[must_use]
    pub fn draw(&self, marks: impl IntoIterator<Item = (Point, FrameItem)>, annotations: impl IntoIterator<Item = (Point, FrameItem)>) -> (Frame, Point) {
        let mut data = Frame::hard(self.size);
        data.push_multiple(marks);
        data.clip(Curve::rect(self.size));
        let mut frame = Frame::hard(self.size);
        frame.push_multiple(annotations);
        let bounds = occupied_bounds(&frame);
        frame.prepend_frame(Point::zero(), data);
        (enclose(frame, bounds).with_kind(FrameKind::Hard), -bounds.min)
    }
}

#[derive(Debug)]
pub struct Series<T, const N: usize> {
    pub mut(self) records: Vec<(T, [Option<Point>; N])>,
    viewport: AABB<[f64; 2]>,
    samples: OnceLock<RTree<GeomWithData<[f64; 2], [usize; 2]>>>,
}

impl<T, const N: usize> Series<T, N> {
    #[must_use]
    pub fn nearest(&self, point: Point) -> Option<(&T, Point)> {
        let query = self.query(point)?;
        let samples = self.samples.get_or_init(|| {
            RTree::bulk_load(
                self.records
                    .iter()
                    .enumerate()
                    .flat_map(|(row, (_, points))| points.iter().enumerate().filter_map(move |(anchor, &sample)| Some(GeomWithData::new(self.query(sample?)?, [row, anchor]))))
                    .collect(),
            )
        });
        let [row, anchor] = samples.nearest_neighbors(&query).into_iter().map(|entry| entry.data).min()?;
        let (record, points) = &self.records[row];
        Some((record, points[anchor]?))
    }

    fn query(&self, point: Point) -> Option<[f64; 2]> {
        let position = coordinates(point);
        self.viewport.contains_point(&position).then_some(position)
    }

    #[must_use]
    pub fn table<const C: usize>(&self, mut row: impl FnMut(&T) -> (Content, [Content; C]), key_heading: Content, headings: [Content; C]) -> TableElem {
        let cells = |label, values: [Content; C]| iter::once(label).chain(values.into_iter().map(TableCell::new)).map(|cell| TableItem::Cell(Packed::new(cell)));
        let header = TableHeader::new(cells(TableCell::new(key_heading), headings).collect());
        let columns = TrackSizings(iter::repeat_n(Sizing::Auto, header.children.len()).collect());
        let rows = self.records.iter().flat_map(|(record, _)| {
            let (key, values) = row(record);
            let label = TableCell::new(key).with_kind(Smart::Custom(TableCellKind::Header(NonZero::<u32>::MIN, TableHeaderScope::Row)));
            cells(label, values).map(TableChild::Item)
        });
        TableElem::new(iter::once(TableChild::Header(Packed::new(header))).chain(rows).collect()).with_columns(columns)
    }

    pub fn runs(&self) -> impl Iterator<Item = impl DoubleEndedIterator<Item = (&T, [Point; N])> + Clone> {
        self.ranges().map(|range| self.records[range].iter().filter_map(|(row, points)| Some((row, points.try_map(core::convert::identity)?))))
    }

    fn ranges(&self) -> impl Iterator<Item = Range<usize>> {
        self.records.iter().positions(|(_, points)| points.iter().all(Option::is_some)).map(|row| row..row + 1).coalesce(|current, next| match next.start {
            start if start == current.end => Ok(current.start..next.end),
            _ => Err((current, next)),
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn fit<T>(scale: Continuous<T>, values: impl IntoIterator<Item = f64>) -> Option<Continuous<T>>
where T: Transform {
    let [start, end] = scale.get_domain();
    let reflected = scale.clone().domain([-start, -end]);
    let groups = values
        .into_iter()
        .filter_map(|value| {
            let preferred = scale.admits(value);
            (preferred || reflected.admits(value)).then_some((preferred, value))
        })
        .into_grouping_map()
        .minmax_by(|_, left, right| left.total_cmp(right));
    let (_, bounds) = groups.into_iter().max_by_key(|&(preferred, _)| preferred)?;
    let (low, high) = bounds.into_option()?;
    Some(scale.domain(match start.total_cmp(&end) {
        core::cmp::Ordering::Greater => [high, low],
        _ => [low, high],
    }))
}
