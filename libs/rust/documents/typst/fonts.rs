use core::iter;

use rayon::iter::{Either, IndexedParallelIterator, IntoParallelIterator, ParallelIterator as _};
use read_fonts::{FileRef, FontRef};
use typst::foundations::Bytes;
use typst::text::{Font, FontInfo};
use validated::Validated;

use crate::TypstError;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn load<B>(buffers: B) -> Validated<Vec<(Font, FontInfo)>, TypstError>
where
    B: IntoParallelIterator<Item = Bytes>,
    B::Iter: IndexedParallelIterator,
{
    fn read_face(data: &Bytes, index: usize, face: u32) -> Result<(Font, FontInfo), TypstError> {
        Font::new(data.clone(), face)
            .map(|font| {
                let info = font.info().clone();
                (font, info)
            })
            .ok_or_else(|| TypstError::Font { index, face, source: FontRef::from_index(data, face).err() })
    }
    buffers
        .into_par_iter()
        .enumerate()
        .flat_map_iter(|(index, data)| {
            let count = FileRef::new(&data).map(|file| match file {
                FileRef::Font(_) => 1,
                FileRef::Collection(collection) => collection.len(),
            });
            match count {
                Ok(count) => Either::Right((0..count).map(move |face| read_face(&data, index, face))),
                Err(source) => Either::Left(iter::once(Err(TypstError::Font { index, face: 0, source: Some(source) }))),
            }
        })
        .collect()
}
