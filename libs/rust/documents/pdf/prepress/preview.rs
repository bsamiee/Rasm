use core::num::NonZero;

use hayro_interpret::RenderContent;
use image::GrayImage;
use itertools::Itertools as _;
use kurbo::{Point, Rect};
use pdf_oxide::rendering::SeparationPlate;

use super::separations::{self, Separations};
use crate::layers::{Event, Session};
use crate::proofs::{Raster, Renderer};
use crate::{Document, PageError, PdfError};

// --- [TYPES] ----------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Preview {
    document: Document,
}

impl Preview {
    pub fn new(document: &Document) -> Result<Self, PdfError> {
        Session::new(document)?.as_ref().map_or_else(|| Ok(Self { document: document.clone() }), Self::from_session)
    }

    pub fn from_session(session: &Session<'_>) -> Result<Self, PdfError> {
        session.preview(Event::Print).map(|document| Self { document })
    }

    pub fn renderer(&self, raster: &Raster) -> Result<Renderer<'_>, PdfError> {
        let mut raster = raster.clone();
        raster.interpreter.get_or_insert_default().render_content = RenderContent::PAGE;
        Renderer::new(&self.document, &raster)
    }

    pub fn plates(&self, pages: impl IntoIterator<Item = usize>, dpi: NonZero<u32>) -> Result<impl Iterator<Item = Result<Separations, PageError>>, PdfError> {
        separations::plates(&self.document, pages, dpi)
    }

    pub fn plate(&self, page: usize, ink: &str, dpi: NonZero<u32>) -> Result<Separations, PdfError> {
        separations::plate(&self.document, page, ink, dpi)
    }
}

impl AsRef<Document> for Preview {
    fn as_ref(&self) -> &Document { &self.document }
}

#[derive(Debug, Clone, Copy)]
pub struct Inks<'page, 'selection> {
    page: &'page Separations,
    selected: Option<&'selection [&'selection str]>,
}

impl<'page, 'selection> Inks<'page, 'selection> {
    #[must_use]
    pub const fn new(page: &'page Separations, selected: Option<&'selection [&'selection str]>) -> Self { Self { page, selected } }

    pub fn plates(&self) -> impl Iterator<Item = &'page SeparationPlate> {
        self.page.plates.iter().filter(move |plate| self.includes(&plate.ink_name))
    }

    pub fn samples(&self, point: Point) -> Option<impl Iterator<Item = (&'page str, u8)>> {
        self.page.sample(point).map(|samples| samples.filter(move |(name, _)| self.includes(name)))
    }

    pub fn over_limit(&self, percent: f32) -> impl Iterator<Item = Rect> {
        let plates = self.plates().collect::<Vec<_>>();
        let mapper = self.page.pixels_to_page;
        let bounds = self.page.size.to_rect();
        let (width, samples) = plates.first().map_or((1, 0), |plate| (plate.width as usize, plate.data.len()));
        (0..samples).filter(move |&index| {
            let sum = plates.iter().map(|plate| u32::from(plate.data[index])).sum::<u32>();
            sum as f32 * 100. / f32::from(u8::MAX) > percent
        }).map(move |index| (index, index + 1)).coalesce(move |(start, end), next| match end == next.0 && !end.is_multiple_of(width) {
            true => Ok((start, next.1)),
            false => Err(((start, end), next)),
        }).map(move |(start, end)| {
            let x = (start % width) as f64;
            let y = (start / width) as f64;
            mapper.transform_rect_bbox(Rect::new(x, y, x + (end - start) as f64, y + 1.)).intersect(bounds)
        })
    }

    pub fn image(&self, name: &str) -> Result<Option<GrayImage>, PdfError> {
        self.plates().find(|plate| plate.ink_name == name).map(|plate| {
            let SeparationPlate { width, height, data, .. } = plate;
            let error = || PdfError::Raster { width: u64::from(*width), height: u64::from(*height) };
            let mut samples = Vec::new();
            samples.try_reserve_exact(data.len()).map_err(|_| error())?;
            samples.extend(data.iter().map(|&sample| u8::MAX - sample));
            GrayImage::from_raw(*width, *height, samples).ok_or_else(error)
        }).transpose()
    }

    fn includes(&self, name: &str) -> bool { self.selected.is_none_or(|selected| selected.contains(&name)) }
}
