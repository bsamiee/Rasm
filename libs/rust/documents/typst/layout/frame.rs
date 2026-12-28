use core::{iter, slice};

use typst::layout::{Abs, Frame, FrameItem, GroupItem, Point, Rect, Size, Transform};
use typst::visualize::{Image, ImageKind, Shape};

use self::geometry::{Clip, Coverage};
use crate::fonts::glyph_bounds;

pub(crate) mod geometry;

pub(crate) fn project_frames<'frame, S, T>(
    roots: impl IntoIterator<Item = (&'frame Frame, S)>,
    descend: impl Fn(S, &'frame GroupItem, Transform) -> S,
    project: impl Fn(&S, &'frame FrameItem, Transform) -> Option<T>,
) -> impl Iterator<Item = T>
where
    S: Clone,
{
    let mut roots = roots.into_iter();
    let mut frames = Vec::<(Transform, slice::Iter<'frame, (Point, FrameItem)>, S)>::new();
    iter::from_fn(move || {
        let next = frames.last_mut().map(|(transform, items, state)| {
            let item = items.next().map(|(position, item)| (transform.pre_concat(Transform::translate(position.x, position.y)), item));
            (item, state)
        });
        Some(match next {
            Some((Some((transform, FrameItem::Group(group))), state)) => {
                let transform = transform.pre_concat(group.transform);
                let child = descend(state.clone(), group, transform);
                frames.push((transform, group.frame.items(), child));
                None
            }
            Some((Some((transform, item)), state)) => project(state, item, transform),
            Some((None, _)) => {
                drop(frames.pop());
                None
            }
            None => {
                let (frame, state) = roots.next()?;
                frames.push((Transform::identity(), frame.items(), state));
                None
            }
        })
    })
    .flatten()
}

#[must_use]
pub fn ink_bounds(frame: &Frame) -> Option<Rect> { project_frames([(frame, None)], Clip::descend, |clip, item, transform| item_ink(item, transform, clip.as_deref())).reduce(union) }

pub(super) fn item_ink(item: &FrameItem, transform: Transform, clip: Option<&Clip<'_>>) -> Option<Rect> {
    let bounds = |rect| Coverage::project(transform, clip, rect).map(|coverage| coverage.bounds());
    match item {
        FrameItem::Text(text) => text
            .glyphs
            .iter()
            .scan(Point::zero(), |cursor, glyph| {
                let (next, ink) = glyph_bounds(text, glyph, *cursor);
                *cursor = next;
                Some(ink.and_then(bounds))
            })
            .flatten()
            .reduce(union),
        FrameItem::Shape(shape, _) => (shape.fill.is_some() || shape.stroke.is_some()).then(|| shape_bounds(shape)).and_then(bounds),
        FrameItem::Image(image, size, _) => image_ink(image, *size).and_then(bounds),
        FrameItem::Group(_) | FrameItem::Link(..) | FrameItem::Tag(_) => None,
    }
}

pub(crate) fn shape_bounds(shape: &Shape) -> Rect {
    match (&shape.fill, &shape.stroke) {
        (Some(_), Some(_)) => union(shape.bbox(false), shape.bbox(true)),
        _ => shape.bbox(true),
    }
}

pub(crate) fn image_ink(image: &Image, size: Size) -> Option<Rect> {
    let allocated = Rect::from_pos_size(Point::zero(), size);
    match image.kind() {
        ImageKind::Svg(svg) => {
            let root = svg.tree().root();
            let rect = root.abs_layer_bounding_box();
            let position = |x, y| Point::new(size.x * (f64::from(x) / svg.width()), size.y * (f64::from(y) / svg.height()));
            let ink = Rect::new(position(rect.left(), rect.top()), position(rect.right(), rect.bottom()));
            (!root.children().is_empty()).then_some(ink).and_then(|ink| intersect(allocated, ink))
        }
        ImageKind::Raster(_) | ImageKind::Pdf(_) => Some(allocated),
    }
}

pub(crate) fn union(left: Rect, right: Rect) -> Rect { Rect::new(left.min.min(right.min), left.max.max(right.max)) }

pub(crate) fn intersect(clip: Rect, ink: Rect) -> Option<Rect> {
    let rect = Rect::new(clip.min.max(ink.min), clip.max.min(ink.max));
    rect.size().all(|&length| length > Abs::zero()).then_some(rect)
}
