use rayon::iter::{IndexedParallelIterator, IntoParallelIterator, ParallelIterator as _};
use read_fonts::{FileRef, ReadError};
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
    buffers
        .into_par_iter()
        .enumerate()
        .map(|(index, data)| {
            let refused = |face: u32, source: Option<ReadError>| TypstError::Font { index, face, source };
            FileRef::new(&data)
                .map_err(|source| refused(0, Some(source)))?
                .fonts()
                .zip(0_u32..)
                .map(|(read, face)| {
                    read.map_err(|source| refused(face, Some(source)))?;
                    Font::new(data.clone(), face)
                        .map(|font| {
                            let info = font.info().clone();
                            (font, info)
                        })
                        .ok_or_else(|| refused(face, None))
                })
                .collect::<Result<Vec<_>, _>>()
        })
        .collect::<Validated<Vec<_>, _>>()
        .map(|buffers| buffers.into_iter().flatten().collect())
}
