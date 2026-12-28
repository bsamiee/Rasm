use core::num::NonZero;

use rustc_hash::FxHashMap;
use typst::foundations::{Bytes, Content, Smart};
use typst::layout::{Frame, FrameItem, FrameKind, GroupItem, Point, Sides, Transform};
use typst::visualize::Curve;
use typst_kit::diagnostics::DiagnosticWorld;
use typst_layout::{Page, PagedDocument};
use typst_pdf::PdfOptions;

use super::Imposition;
use crate::TypstError;

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Imposition<'_> {
    #[must_use]
    pub fn document(&self) -> &PagedDocument { self.document.get_or_init(|| self.render()) }

    pub fn pdf(&self, world: Option<&dyn DiagnosticWorld>, options: PdfOptions) -> Result<Bytes, TypstError> { super::super::pdf(world, self.document(), &super::press_options(options)) }

    fn render(&self) -> PagedDocument {
        let pages = self.source.pages();
        let mut artwork = FxHashMap::default();
        let output = self
            .sides()
            .enumerate()
            .map(|(index, (size, placements))| {
                let mut frame = Frame::hard(size);
                frame.push_multiple(placements.iter().filter_map(|placement| {
                    let (page, transform) = placement.page?;
                    let (background, bleed) = artwork.entry(page).or_insert_with(|| media(&pages[page.get() - 1]));
                    let clip = placement.clip;
                    let transform = Transform::translate(-clip.min.x, -clip.min.y).pre_concat(transform).pre_concat(Transform::translate(-bleed.x, -bleed.y));
                    let mut clipped = Frame::soft(clip.size());
                    clipped.push(Point::zero(), FrameItem::Group(GroupItem { transform, ..GroupItem::new(background.clone()) }));
                    Some((clip.min, FrameItem::Group(GroupItem { clip: Some(Curve::rect(clip.size())), ..GroupItem::new(clipped) })))
                }));
                Page { frame, bleed: Sides::default(), fill: Smart::Auto, numbering: None, supplement: Content::empty(), number: NonZero::<usize>::MIN.strict_add(index).get() as u64 }
            })
            .collect();
        PagedDocument::new(output, typst::model::Document::info(self.source).clone())
    }
}

fn media(page: &Page) -> (Frame, Point) {
    let origin = Point::new(page.bleed.left, page.bleed.top);
    let mut artwork = page.frame.clone().with_kind(FrameKind::Soft);
    artwork.retain(printable);
    let mut frame = Frame::hard(artwork.size() + page.bleed.sum_by_axis());
    frame.push(origin, FrameItem::Group(GroupItem::new(artwork)));
    page.fill_or_transparent().into_iter().for_each(|paint| frame.fill(paint));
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
