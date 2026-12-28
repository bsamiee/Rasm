use core::iter;
use core::num::NonZero;

use rustc_hash::{FxHashMap, FxHashSet};
use typst::foundations::{Bytes, Content, Smart};
use typst::layout::{Frame, FrameItem, FrameKind, GroupItem, Point, Sides, Transform};
use typst::visualize::{Curve, Geometry};
use typst_kit::diagnostics::DiagnosticWorld;
use typst_layout::{Page, PagedDocument};
use typst_pdf::PdfOptions;
use typst_syntax::Span;

use super::Imposition;
use crate::TypstError;

impl Imposition<'_> {
    #[must_use]
    pub fn document(&self) -> &PagedDocument {
        self.document.get_or_init(|| self.render())
    }

    pub fn pdf(&self, world: Option<&dyn DiagnosticWorld>, options: PdfOptions) -> Result<Bytes, TypstError> {
        super::super::pdf(world, self.document(), &PdfOptions { tagged: false, ..options })
    }

    fn render(&self) -> PagedDocument {
        let pages = self.source.pages();
        let media = self.sides().flat_map(|(_, placements)| placements.iter().filter_map(|placement| placement.page.map(|(page, _)| page)))
            .collect::<FxHashSet<_>>().into_iter().map(|page| (page, media(&pages[page.get() - 1]))).collect::<FxHashMap<_, _>>();
        let output = self.sides().enumerate().map(|(index, (size, placements))| {
            let mut frame = Frame::hard(size);
            frame.push_multiple(placements.iter().filter_map(|placement| {
                let (page, transform) = placement.page?;
                let (background, bleed) = &media[&page];
                let clip = placement.clip;
                let transform = Transform::translate(-clip.min.x, -clip.min.y).pre_concat(transform).pre_concat(Transform::translate(-bleed.x, -bleed.y));
                let mut clipped = Frame::soft(clip.size());
                clipped.push(Point::zero(), FrameItem::Group(GroupItem { transform, ..GroupItem::new(background.clone()) }));
                Some((clip.min, FrameItem::Group(GroupItem { clip: Some(Curve::rect(clip.size())), ..GroupItem::new(clipped) })))
            }));
            Page { frame, bleed: Sides::default(), fill: Smart::Auto, numbering: None, supplement: Content::empty(), number: NonZero::<usize>::MIN.strict_add(index).get() as u64 }
        }).collect();
        PagedDocument::new(output, typst::model::Document::info(self.source).clone())
    }
}

fn media(page: &Page) -> (Frame, Point) {
    let origin = Point::new(page.bleed.left, page.bleed.top);
    let trim = page.frame.size();
    let mut artwork = page.frame.clone().with_kind(FrameKind::Soft);
    artwork.retain(printable);
    let mut frame = Frame::new(trim, page.frame.kind());
    let fill = page.fill_or_transparent().map(|paint| {
        (Point::zero(), FrameItem::Shape(Geometry::Rect(trim + page.bleed.sum_by_axis()).filled(paint), Span::detached()))
    });
    frame.push_multiple(fill.into_iter().chain(iter::once((origin, FrameItem::Group(GroupItem::new(artwork))))));
    (frame, origin)
}

fn printable(item: &mut FrameItem) -> bool {
    match item {
        FrameItem::Tag(_) | FrameItem::Link(..) => false,
        FrameItem::Group(group) => {
            group.parent = None;
            group.frame.retain(printable);
            !group.frame.is_empty()
        }
        _ => true,
    }
}
