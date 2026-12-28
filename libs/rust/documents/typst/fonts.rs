use core::iter;
use core::num::NonZero;
use core::slice;
use std::sync::{Arc, LazyLock};

use rayon::iter::{Either, IndexedParallelIterator, IntoParallelIterator, ParallelIterator};
use read_fonts::types::GlyphId16;
use read_fonts::{FileRef, FontRef};
use typst::foundations::Bytes;
use typst::layout::{FrameItem, GroupItem, Point, Transform};
use typst::text::{Font, FontInfo, Glyph, TextItem};
use typst_kit::fonts::{FontSource, FontStore};
use typst_layout::PagedDocument;
use validated::Validated;

use crate::TypstError;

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
    let mut pages = document.pages().iter().enumerate();
    let mut frames = Vec::<(NonZero<usize>, Transform, slice::Iter<'_, (Point, FrameItem)>, S)>::new();
    iter::from_fn(move || {
        loop {
            match frames.last_mut() {
                None => {
                    let (index, page) = pages.next()?;
                    frames.push((NonZero::<usize>::MIN.strict_add(index), Transform::identity(), page.frame.items(), S::default()));
                }
                Some((page, transform, items, state)) => {
                    let page = *page;
                    let placed = |position: &Point| transform.pre_concat(Transform::translate(position.x, position.y));
                    match items.next() {
                        Some((position, FrameItem::Group(group))) => {
                            let transform = placed(position).pre_concat(group.transform);
                            let child = (page, transform, group.frame.items(), descend(state, group, transform));
                            frames.push(child);
                        }
                        Some((position, FrameItem::Text(text))) => break Some((Run { page, transform: placed(position), text }, state.clone())),
                        Some(_) => {}
                        None => drop(frames.pop()),
                    }
                }
            }
        }
    })
}
