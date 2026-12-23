use core::iter;

use rayon::iter::{Either, IndexedParallelIterator, IntoParallelIterator, ParallelIterator};
use read_fonts::{FileRef, FontRef};
use typst::foundations::Bytes;
use typst::text::{Font, FontInfo};
use typst_kit::fonts::FontSource;
use validated::Validated;

use crate::TypstError;

// --- [TYPES] ---------------------------------------------------------------------------

struct Face {
    data: Bytes,
    index: u32,
}

impl FontSource for Face {
    fn load(&self) -> Option<Font> { Font::new(self.data.clone(), self.index) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn discover<B>(buffers: B) -> Validated<Vec<(impl FontSource, FontInfo)>, TypstError>
where
    B: IntoParallelIterator<Item = Bytes>,
    B::Iter: IndexedParallelIterator,
{
    faces(buffers, |data, index| FontInfo::new(data, index).map(|info| (Face { data: data.clone(), index }, info))).collect()
}

#[must_use]
pub fn load<B>(buffers: B) -> Validated<Vec<(Font, FontInfo)>, TypstError>
where
    B: IntoParallelIterator<Item = Bytes>,
    B::Iter: IndexedParallelIterator,
{
    faces(buffers, |data, index| {
        Font::new(data.clone(), index).map(|font| {
            let info = font.info().clone();
            (font, info)
        })
    })
    .collect()
}

fn faces<B, T>(buffers: B, parse: impl Fn(&Bytes, u32) -> Option<T> + Copy + Send + Sync) -> impl ParallelIterator<Item = Result<T, TypstError>>
where
    B: IntoParallelIterator<Item = Bytes>,
    B::Iter: IndexedParallelIterator,
    T: Send,
{
    buffers.into_par_iter().enumerate().flat_map_iter(move |(index, data)| {
        let count = FileRef::new(&data).map(|file| match file {
            FileRef::Font(_) => 1,
            FileRef::Collection(collection) => collection.len(),
        });
        let read_face = move |face| parse(&data, face).ok_or_else(|| TypstError::Font { index, face, source: FontRef::from_index(&data, face).err() });
        match count {
            Ok(count) => Either::Right((0..count).map(read_face)),
            Err(source) => Either::Left(iter::once(Err(TypstError::Font { index, face: 0, source: Some(source) }))),
        }
    })
}
