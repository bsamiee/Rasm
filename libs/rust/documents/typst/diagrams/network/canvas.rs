use merman_layout_shoal::Side;
use rstar::RTree;
use rstar::primitives::{GeomWithData, Rectangle};
use typst::layout::{Angle, Frame, FrameItem, GroupItem, Point, Rect, Transform};
use typst::syntax::Span;
use typst::visualize::{FillRule, Geometry, Shape};

use crate::layout::curve::contains;
use crate::layout::frame::geometry::{Coverage, coordinates};
use crate::layout::frame::{shape_bounds, union};
use super::{Drawing, Marker, Panel, Target};

// --- [LAYERS] --------------------------------------------------------------------------

pub(super) struct Canvas {
    frame: Frame,
    bounds: Rect,
    layers: Vec<GeomWithData<Rectangle<[f64; 2]>, (usize, Target<usize, usize>)>>,
}

impl Canvas {
    pub(super) fn new(bounds: Rect) -> Self {
        Self { frame: Frame::hard(bounds.size()), bounds, layers: Vec::new() }
    }

    pub(super) fn panel(&mut self, target: Target<usize, usize>, offset: Point, geometry: impl FnOnce() -> Geometry, panel: Panel) -> Option<Frame> {
        match (panel.fill, panel.stroke) {
            (None, None) => {}
            (fill, stroke) => self.shape(target, offset, Shape { geometry: geometry(), fill, fill_rule: FillRule::default(), stroke }),
        }
        panel.body
    }

    pub(super) fn shape(&mut self, target: Target<usize, usize>, offset: Point, shape: Shape) {
        self.push(target, offset, shape_bounds(&shape), FrameItem::Shape(shape, Span::detached()));
    }

    pub(super) fn marker(&mut self, target: Target<usize, usize>, offset: Point, marker: Marker, side: Side) {
        let transform = Transform::rotate(Angle::deg(match side {
            Side::Left => 0.0,
            Side::Top => 90.0,
            Side::Right => 180.0,
            Side::Bottom => -90.0,
        }));
        Coverage::project(transform, None, marker.bounds).map(|coverage| {
            let mut frame = Frame::hard(marker.bounds.size());
            frame.push(Point::zero(), FrameItem::Shape(marker.shape, Span::detached()));
            let group = GroupItem { transform, ..GroupItem::new(frame) };
            (coverage.bounds(), FrameItem::Group(group))
        }).into_iter().for_each(|(bounds, item)| self.push(target, offset, bounds, item));
    }

    pub(super) fn centered(&mut self, target: Target<usize, usize>, center: Point, body: Frame) {
        let offset = center - (body.size() / 2.0).to_point();
        let bounds = Rect::from_pos_size(Point::zero(), body.size());
        self.push(target, offset, bounds, FrameItem::Group(GroupItem::new(body)));
    }

    fn push(&mut self, target: Target<usize, usize>, offset: Point, bounds: Rect, item: FrameItem) {
        let (min, max) = (offset + bounds.min, offset + bounds.max);
        self.bounds = union(self.bounds, Rect::new(min, max));
        let area = Rectangle::from_corners(coordinates(min), coordinates(max));
        self.layers.push(GeomWithData::new(area, (self.frame.layer(), target)));
        self.frame.push(offset, item);
    }

    pub(super) fn finish(mut self) -> (Frame, Point, RTree<GeomWithData<Rectangle<[f64; 2]>, (usize, Target<usize, usize>)>>) {
        let origin = -self.bounds.min;
        self.frame.translate_visual(origin);
        self.frame.set_size(self.bounds.size());
        (self.frame, origin, RTree::bulk_load(self.layers))
    }
}

// --- [PICKING] -------------------------------------------------------------------------

impl<N, E> Drawing<N, E> {
    #[must_use]
    pub fn pick(&self, point: Point) -> Option<Target<&N, &E>> {
        let layers = self.frame.items().as_slice();
        self.index.locate_all_at_point(coordinates(point - self.origin))
            .filter_map(|entry| {
                let (layer, target) = entry.data;
                let (offset, item) = &layers[layer];
                let local = point - *offset;
                let covers = match (target, item) {
                    (_, FrameItem::Shape(shape, _)) => contains(shape, local),
                    (Target::StartMarker(_) | Target::EndMarker(_), FrameItem::Group(marker)) => match marker.frame.items().next()? {
                        (_, FrameItem::Shape(shape, _)) => contains(shape, local.transform(marker.transform.invert()?)),
                        _ => false,
                    },
                    (_, FrameItem::Group(group)) => !group.frame.is_empty(),
                    _ => false,
                };
                covers.then_some((layer, target))
            })
            .max_by_key(|&(layer, _)| layer)
            .and_then(|(_, target)| Some(match target {
                Target::Node(index) => Target::Node(self.endpoints.get_index(index)?.0),
                Target::Group(index) => Target::Group(self.endpoints.get_index(index)?.0),
                Target::Title(index) => Target::Title(self.endpoints.get_index(index)?.0),
                Target::Edge(index) => Target::Edge(&self.edges[index]),
                Target::Label(index, position) => Target::Label(&self.edges[index], position),
                Target::StartMarker(index) => Target::StartMarker(&self.edges[index]),
                Target::EndMarker(index) => Target::EndMarker(&self.edges[index]),
            }))
    }
}

