use core::cmp::Ordering;

use tiny_skia::{IntRect, Pixmap, Rect, Transform};
use typst::foundations::Smart;
use typst::layout::{self, Abs, Frame, FrameItem, FrameKind, GroupItem, Point, Sides, Size};
use typst::visualize::Paint;
use typst_layout::Page;

use super::{Projection, projected};

pub(super) fn render(page: &Page, projection: &Projection, bounds: IntRect) -> Option<(Transform, Pixmap)> {
    let density = projection.options.pixel_per_pt.get().cast::<f32>();
    let offset = |edge| Abs::pt(-f64::from(edge) / f64::from(density));
    let origin = Point::new(offset(bounds.left()), offset(bounds.top()));
    let bleed = Point::new(projection.bleed.left, projection.bleed.top);
    let transform = translate(translate(Transform::from_scale(density, density), origin), bleed);
    let whole = (0, 0, projection.pixels.x, projection.pixels.y);
    let region = (bounds.left(), bounds.top(), bounds.width(), bounds.height());
    let pixmap = match region {
        full if full == whole => typst_render::render(page, &projection.options),
        (_, _, width, height) => {
            let size = Size::new(length(width, density)?, length(height, density)?);
            let visible = Rect::from_ltrb(-1.0, -1.0, f64::from(width).cast::<f32>() + 1.0, f64::from(height).cast::<f32>() + 1.0)?;
            let content = select(&page.frame, transform, visible).with_kind(FrameKind::Soft);
            typst_render::render(&tile(page, projection.size, size, origin, bleed, content), &projection.options)
        }
    };
    Some((transform, pixmap))
}

fn tile(page: &Page, paper_size: Size, size: Size, origin: Point, bleed: Point, content: Frame) -> Page {
    let mut paper = Frame::hard(paper_size);
    let fill = match &page.fill {
        Smart::Custom(Some(fill @ (Paint::Gradient(_) | Paint::Tiling(_)))) => {
            paper.fill(fill.clone());
            Smart::Custom(None)
        }
        fill => fill.clone(),
    };
    paper.push(bleed, FrameItem::Group(GroupItem::new(content)));
    let mut frame = Frame::soft(size);
    frame.push(origin, FrameItem::Group(GroupItem::new(paper)));
    Page { frame, bleed: Sides::default(), fill, ..page.clone() }
}

fn select(frame: &Frame, transform: Transform, region: Rect) -> Frame {
    let mut selected = Frame::new(frame.size(), frame.kind());
    selected.push_multiple(frame.items().filter_map(|(pos, item)| {
        let transform = translate(transform, *pos);
        match item {
            FrameItem::Link(..) | FrameItem::Tag(_) => None,
            FrameItem::Group(group) => {
                let layout::Transform { sx, ky, kx, sy, tx, ty } = group.transform;
                let local = Transform::from_row(sx.get().cast(), ky.get().cast(), kx.get().cast(), sy.get().cast(), pts(tx), pts(ty));
                let content = select(&group.frame, transform.pre_concat(local), region);
                (!content.is_empty()).then(|| FrameItem::Group(GroupItem { frame: content, ..group.clone() }))
            }
            _ => extent(item)
                .and_then(|bounds| {
                    let min = bounds.min.min(bounds.max);
                    let max = bounds.min.max(bounds.max);
                    Rect::from_ltrb(pts(min.x), pts(min.y), pts(max.x), pts(max.y))?.transform(transform)
                })
                .is_none_or(|rect| rect.intersect(&region).is_some())
                .then(|| item.clone()),
        }
        .map(|item| (*pos, item))
    }));
    selected
}

fn extent(item: &FrameItem) -> Option<layout::Rect> {
    match item {
        FrameItem::Image(_, size, _) => Some(layout::Rect::from_pos_size(Point::zero(), *size)),
        FrameItem::Shape(shape, _) if shape.stroke.is_none() => Some(shape.bbox(false)),
        FrameItem::Text(text) if text.stroke.is_none() => {
            let font = text.font.ttf().tables();
            let outline = font.glyf.is_some() || font.cff.is_some() || font.cff2.is_some();
            let decorated = font.bdat.is_some() || font.cbdt.is_some() || font.colr.is_some() || font.ebdt.is_some() || font.sbix.is_some() || font.svg.is_some();
            (outline && !decorated).then(|| text.bbox())
        }
        _ => None,
    }
}

fn translate(transform: Transform, point: Point) -> Transform { transform.pre_translate(pts(point.x), pts(point.y)) }

fn pts(length: Abs) -> f32 { length.to_pt().cast() }

fn length(pixels: u32, density: f32) -> Option<Abs> {
    let points = (f64::from(pixels) / f64::from(density)).cast::<f32>();
    let points = match projected(points, density).cmp(&pixels) {
        Ordering::Less => points.next_up(),
        Ordering::Equal => points,
        Ordering::Greater => points.next_down(),
    };
    (points.is_finite() && projected(points, density) == pixels).then(|| Abs::pt(f64::from(points)))
}
