use hayro_interpret::RenderContent;
use image::GrayImage;
use itertools::Itertools as _;
use kurbo::{Point, Rect};
use pdf_oxide::rendering::SeparationPlate;

use super::separations::Separations;
use crate::editing::annotations;
use crate::layers::{Event, Session};
use crate::proofs::{Raster, Renderer};
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, derive_more::AsRef)]
pub struct Preview {
    document: Document,
}

impl Preview {
    pub fn new(document: &Document) -> Result<Self, PdfError> { Session::new(document)?.as_ref().map_or_else(|| Ok(Self { document: annotations::printed(document)? }), Self::from_session) }

    pub fn from_session(session: &Session<'_>) -> Result<Self, PdfError> { Ok(Self { document: annotations::printed(&session.preview(Event::Print)?)? }) }

    pub fn renderer(&self, raster: &Raster) -> Result<Renderer<'_>, PdfError> {
        let mut raster = raster.clone();
        raster.interpreter.get_or_insert_default().render_content = RenderContent::PAGE;
        Renderer::new(&self.document, &raster)
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Inks<'page, 'selection> {
    page: &'page Separations,
    selected: Option<&'selection [&'selection str]>,
}

impl<'page, 'selection> Inks<'page, 'selection> {
    #[must_use]
    pub const fn new(page: &'page Separations, selected: Option<&'selection [&'selection str]>) -> Self { Self { page, selected } }

    // --- [PLATE_SELECTION]

    pub fn plates(&self) -> impl Iterator<Item = &'page SeparationPlate> { self.page.plates.iter().filter(move |plate| self.includes(&plate.ink_name)) }

    #[must_use]
    pub fn samples(&self, point: Point) -> Option<impl Iterator<Item = (&'page str, u8)>> { self.page.sample(point).map(|samples| samples.filter(move |(name, _)| self.includes(name))) }

    pub fn image(&self, name: &str) -> Result<Option<GrayImage>, PdfError> {
        self.plates()
            .find(|plate| plate.ink_name == name)
            .map(|plate| {
                let SeparationPlate { width, height, data, .. } = plate;
                let error = || PdfError::Raster { width: u64::from(*width), height: u64::from(*height) };
                let mut samples = Vec::new();
                samples.try_reserve_exact(data.len())?;
                samples.extend(data.iter().map(|&sample| u8::MAX - sample));
                GrayImage::from_raw(*width, *height, samples).ok_or_else(error)
            })
            .transpose()
    }

    fn includes(&self, name: &str) -> bool { self.selected.is_none_or(|selected| selected.contains(&name)) }

    // --- [INK_COVERAGE]

    pub fn coverage(&self) -> impl ExactSizeIterator<Item = f32> {
        let planes = self.plates().map(|plate| plate.data.as_slice()).collect::<Vec<_>>();
        (0..planes.first().map_or(0, |plane| plane.len())).map(move |index| {
            let sum = planes.iter().map(|plane| u32::from(plane[index])).sum::<u32>();
            sum as f32 * 100.0 / f32::from(u8::MAX)
        })
    }

    pub fn over_limit(&self, percent: f32) -> impl Iterator<Item = Rect> {
        let mapper = self.page.pixels_to_page;
        let bounds = self.page.size.to_rect();
        let width = self.page.grid.width as usize;
        self.coverage()
            .enumerate()
            .filter_map(move |(index, amount)| (amount > percent).then_some((index, index + 1)))
            .coalesce(move |(start, end), next| (end == next.0 && !end.is_multiple_of(width)).then_some((start, next.1)).ok_or(((start, end), next)))
            .map(move |(start, end)| {
                let x = (start % width) as f64;
                let y = (start / width) as f64;
                mapper.transform_rect_bbox(Rect::new(x, y, x + (end - start) as f64, y + 1.0)).intersect(bounds)
            })
    }
}
