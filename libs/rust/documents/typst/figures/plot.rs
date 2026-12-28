use core::iter;

use itertools::Itertools as _;
use rstar::Envelope as _;
use typst::diag::SourceResult;
use typst::layout::{Abs, Axis, Frame, FrameItem, FrameKind, GroupItem, Point, Side};
use typst::visualize::{Curve, CurveItem};
use typst_utils::Get as _;

use super::{Plot, Scale, selection};
use crate::layout::curve::contains;
use crate::layout::geometry::coordinates;
use crate::layout::{enclose, occupied_bounds};

// --- [OPERATIONS] ----------------------------------------------------------------------

impl<X, Y> Plot<X, Y> {
    // --- [AXES]

    pub fn axis<S, I>(
        &self,
        scale: &S,
        side: Side,
        length: Abs,
        gap: Abs,
        locate: impl FnOnce(&S, usize) -> I,
        mut label: impl FnMut(&S::Value) -> SourceResult<Frame>,
    ) -> SourceResult<super::Axis<S::Value>>
    where
        S: Scale<Value: PartialEq>,
        I: IntoIterator<Item = S::Value>,
    {
        let along = side.axis();
        let normal = along.other();
        let width = self.size.get(along);
        let depth = self.size.get(normal);
        let (edge, sign) = match side {
            Side::Top | Side::Left => (Abs::zero(), -1.0),
            Side::Bottom | Side::Right => (depth, 1.0),
        };
        let origin = Point::zero().with(normal, edge);
        let mut measure = |value: &S::Value| -> SourceResult<_> {
            let frame = label(value)?;
            Ok((occupied_bounds(&frame), frame))
        };
        let samples = [0.0, 1.0].into_iter().filter_map(|fraction| scale.interpolate(fraction)).dedup().map(|value| Ok((measure(&value)?, value))).collect::<SourceResult<Vec<_>>>()?;
        let label_width = samples.iter().map(|((bounds, _), _)| bounds.size().get(along)).max().unwrap_or(width);
        let intervals = (width / (label_width + gap)).to_int_checked::<usize>().unwrap_or(1).max(1);
        let ticks = locate(scale, intervals)
            .into_iter()
            .filter_map(|value| {
                let fraction = scale.fraction(&value)?;
                (0.0..=1.0).contains(&fraction).then(|| {
                    let position = width
                        * match along {
                            Axis::X => fraction,
                            Axis::Y => 1.0 - fraction,
                        };
                    (value, origin.with(along, position))
                })
            })
            .collect::<Vec<_>>();
        let lines = |end| ticks.iter().flat_map(move |(_, point)| [CurveItem::Move(*point), CurveItem::Line(point.with(normal, end))]);
        let grid = Curve(lines(depth - edge).collect());
        let ruler = Curve(iter::chain([CurveItem::Move(origin), CurveItem::Line(origin.with(along, width))], lines(edge + length * sign)).collect());
        let labels = ticks
            .iter()
            .map(|(value, point)| {
                let (bounds, frame) = samples.iter().find(|(_, key)| key == value).map_or_else(|| measure(value), |(sample, _)| Ok(sample.clone()))?;
                let half = bounds.size().to_point() / 2.0;
                let position = point.with(normal, edge + (length + gap + half.get(normal)) * sign) - half - bounds.min;
                let center = point.get(along);
                Ok((center - half.get(along)..center + half.get(along), (position, FrameItem::Group(GroupItem::new(frame)))))
            })
            .collect::<SourceResult<Vec<_>>>()?
            .into_iter()
            .sorted_by_key(|(extent, _)| extent.end)
            .dedup_by(|previous, next| next.0.start < previous.0.end + gap)
            .map(|(_, caption)| caption)
            .collect();
        Ok(super::Axis { ruler, grid, ticks, labels })
    }

    // --- [MARKS]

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

    #[must_use]
    pub fn pick(&self, marks: &[(Point, FrameItem)], point: Point) -> Option<usize> {
        selection::viewport(self.size).contains_point(&coordinates(point)).then_some(())?;
        marks.iter().rposition(|(offset, item)| contains(item, point - *offset))
    }
}
