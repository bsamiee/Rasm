use hayro_syntax::page::Page;
use kurbo::{Point, Rect};
use pdf_oxide::PdfDocument;
use validated::Validated;

use crate::{Document, PageError, PdfError};

// --- [MODULES] -------------------------------------------------------------------------

pub mod geometry;
#[cfg(feature = "ocr")]
pub mod ocr;
pub mod resources;
pub mod tables;
pub mod text;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn extract<T, E, P>(document: &Document, pages: P, mut read: impl FnMut(&PdfDocument, usize) -> Result<T, E>) -> Result<Vec<T>, PdfError>
where
    P: IntoIterator<Item = usize>,
    PdfError: From<E>,
{
    collected(page_results(document, pages, move |engine, index, _| read(engine, index).map_err(PdfError::from))?)
}

pub(crate) fn collected<T>(results: impl Iterator<Item = Result<T, PageError>>) -> Result<Vec<T>, PdfError> {
    results.map(|result| result.map_err(Into::into)).collect::<Validated<Vec<_>, _>>().ok().map_err(PdfError::Refused)
}

pub fn page_results<T, P, F>(document: &Document, pages: P, mut read: F) -> Result<impl Iterator<Item = Result<T, PageError>>, PdfError>
where
    P: IntoIterator<Item = usize>,
    F: FnMut(&PdfDocument, usize, &Page<'_>) -> Result<T, PdfError>,
{
    let engine = document.engine()?;
    Ok(document.map_pages(pages, move |index, page| read(&engine, index, page)))
}

fn bounds([first, second, third, fourth]: [Point; 4]) -> Rect { Rect::from_points(first, third).union(Rect::from_points(second, fourth)) }

// --- [EXPORTS] -------------------------------------------------------------------------

pub use geometry::paths;
