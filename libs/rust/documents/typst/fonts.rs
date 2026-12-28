use core::{f64, iter};
use core::num::NonZero;
use std::sync::{Arc, LazyLock};

use rayon::iter::{Either, IndexedParallelIterator, IntoParallelIterator, ParallelIterator};
use read_fonts::types::GlyphId16;
use read_fonts::{FileRef, FontRef};
use typst::foundations::Bytes;
use typst::layout::{Abs, Em, FrameItem, GroupItem, Point, Rect, Transform};
use typst::text::{Font, FontInfo, Glyph, TextItem};
use typst::text::color::{GlyphFrameItem, glyph_frame, should_outline};
use typst::visualize::{LineCap, LineJoin};
use typst_kit::fonts::{FontSource, FontStore};
use typst_layout::PagedDocument;
use ttf_parser::GlyphId;
use validated::Validated;

use crate::TypstError;
use crate::layout::frame::{image_ink, project_frames};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Face {
    pub mut(self) buffer: usize,
    pub mut(self) index: u32,
    pub mut(self) data: Bytes,
}

impl FontSource for Face {
    fn load(&self) -> Option<Font> { Font::new(self.data.clone(), self.index) }
}

#[derive(Debug, Clone, Copy)]
pub struct Run<'document> {
    pub page: NonZero<usize>,
    pub transform: Transform,
    pub text: &'document TextItem,
}

impl<'document> Run<'document> {
    pub fn missing(&self) -> impl Iterator<Item = &'document Glyph> + use<'document> {
        self.text.glyphs.iter().filter(|glyph| GlyphId16::new(glyph.id) == GlyphId16::NOTDEF)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn embedded() -> Arc<FontStore> {
    static STORE: LazyLock<Arc<FontStore>> = LazyLock::new(|| {
        let mut fonts = FontStore::new();
        fonts.extend(typst_kit::fonts::embedded());
        Arc::new(fonts)
    });
    STORE.clone()
}

#[must_use]
pub fn store(
    preferred: impl IntoParallelIterator<Item = Bytes, Iter: IndexedParallelIterator>,
    fallbacks: impl IntoIterator<Item = (impl FontSource, FontInfo)>,
) -> Validated<FontStore, TypstError> {
    discover(preferred).map(|faces| {
        let mut fonts = FontStore::new();
        fonts.extend(faces);
        fonts.extend(fallbacks);
        fonts
    })
}

#[must_use]
pub fn discover(buffers: impl IntoParallelIterator<Item = Bytes, Iter: IndexedParallelIterator>) -> Validated<Vec<(Face, FontInfo)>, TypstError> {
    faces(buffers, |buffer, data, index| {
        FontInfo::new(data, index).map(|info| (Face { buffer, index, data: data.clone() }, info))
    })
}

#[must_use]
pub fn load(buffers: impl IntoParallelIterator<Item = Bytes, Iter: IndexedParallelIterator>) -> Validated<Vec<Font>, TypstError> {
    faces(buffers, |_, data, index| Font::new(data.clone(), index))
}

fn faces<T: Send>(
    buffers: impl IntoParallelIterator<Item = Bytes, Iter: IndexedParallelIterator>,
    parse: impl Fn(usize, &Bytes, u32) -> Option<T> + Sync,
) -> Validated<Vec<T>, TypstError> {
    let parse = &parse;
    buffers
        .into_par_iter()
        .enumerate()
        .flat_map_iter(|(index, data)| {
            let count = FileRef::new(&data).map(|file| match file {
                FileRef::Font(_) => 1,
                FileRef::Collection(collection) => collection.len(),
            });
            let error = move |face, source| TypstError::Font { index, face, source };
            let read = move |face| parse(index, &data, face).ok_or_else(|| error(Some(face), FontRef::from_index(&data, face).err()));
            match count {
                Ok(count) => Either::Right((0..count).map(read)),
                Err(source) => Either::Left(iter::once(Err(error(None, Some(source))))),
            }
        })
        .collect()
}

pub fn runs(document: &PagedDocument) -> impl Iterator<Item = Run<'_>> {
    runs_with(document, |(), _, _| ()).map(|(run, ())| run)
}

pub(crate) fn runs_with<'document, S: Clone + Default>(
    document: &'document PagedDocument, descend: impl Fn(&S, &'document GroupItem, Transform) -> S,
) -> impl Iterator<Item = (Run<'document>, S)> {
    project_frames(
        document.pages().iter().enumerate().map(|(index, page)| (&page.frame, (NonZero::<usize>::MIN.strict_add(index), S::default()))),
        move |(page, state), group, transform| (*page, descend(state, group, transform)),
        |(page, state), item, transform| match item {
            FrameItem::Text(text) => Some((Run { page: *page, transform, text }, state.clone())),
            _ => None,
        },
    )
}

pub(crate) fn glyph_bounds(text: &TextItem, glyph: &Glyph, pen: Point) -> (Point, Option<Rect>) {
    let offset = |x: Em, y: Em| pen + Point::new(x.at(text.size), -y.at(text.size));
    let ink = glyph_ink(text, glyph).map(|rect| {
        let position = offset(glyph.x_offset, glyph.y_offset);
        Rect::new(position + rect.min.min(rect.max), position + rect.min.max(rect.max))
    });
    (offset(glyph.x_advance, glyph.y_advance), ink)
}

fn glyph_ink(text: &TextItem, glyph: &Glyph) -> Option<Rect> {
    let font = &text.font;
    let id = GlyphId(glyph.id);
    match should_outline(font, id) {
        true => {
            let rect = font.ttf().glyph_bounding_box(id)?;
            let point = |x, y| Point::new(font.to_em(x).at(text.size), -font.to_em(y).at(text.size));
            let outset = text.stroke.as_ref().map_or(Abs::zero(), |stroke| {
                let join = match stroke.join {
                    LineJoin::Miter => stroke.miter_limit.get(),
                    LineJoin::Bevel | LineJoin::Round => 1.0,
                };
                let cap = match stroke.cap {
                    LineCap::Square => f64::consts::SQRT_2,
                    LineCap::Butt | LineCap::Round => 1.0,
                };
                stroke.thickness * (0.5 * join.max(cap))
            });
            Some(Rect::new(point(rect.x_min, rect.y_max) + Point::splat(-outset), point(rect.x_max, rect.y_min) + Point::splat(outset)))
        }
        false => {
            let frame = glyph_frame(font, glyph.id)?;
            let scale = text.size / frame.upem;
            let position = frame.item.pos();
            let ink = match &frame.item {
                GlyphFrameItem::Tofu(_, shape) => shape.bbox(true),
                GlyphFrameItem::Image(_, image, size) => image_ink(image, *size)?,
            };
            Some(Rect::new((position + ink.min) * scale, (position + ink.max) * scale))
        }
    }
}
