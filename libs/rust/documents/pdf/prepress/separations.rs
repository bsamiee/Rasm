use core::num::NonZero;

use kurbo::{Rect, Size};
use pdf_oxide::extractors::warnings::Warning;
use pdf_oxide::rendering::{SeparationPlate, render_separations};
use uom::si::area::square_inch;
use uom::si::f64::Area;

use crate::document::POINTS_PER_INCH;
use crate::extraction::page_results;
use crate::{Document, PageError, PdfError, frame};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Separations {
    pub page: usize,
    pub mut(self) size: Size,
    pub mut(self) plates: Vec<SeparationPlate>,
    pub warnings: Vec<Warning>,
}

impl Separations {
    pub fn ink_areas(&self, region: Rect) -> impl Iterator<Item = (&str, Area)> {
        let region = region.intersect(self.size.to_rect());
        self.plates.iter().map(move |plate| {
            let cell = Size::new(self.size.width / f64::from(plate.width), self.size.height / f64::from(plate.height));
            let samples = |a: f64, b: f64, step: f64, limit: u32| a.div_euclid(step).to_int_saturating::<u32>()..(b / step).ceil().to_int_saturating::<u32>().min(limit);
            let rows = samples(region.y0, region.y1, cell.height, plate.height);
            let columns = samples(region.x0, region.x1, cell.width, plate.width);
            let coverage = rows.flat_map(move |y| columns.clone().map(move |x| (x, y))).map(|(x, y)| {
                let pixel = Rect::from_origin_size((f64::from(x) * cell.width, f64::from(y) * cell.height), cell);
                let index = (y * plate.width + x) as usize;
                pixel.intersect(region).area() * f64::from(plate.data[index]) / f64::from(u8::MAX)
            }).sum::<f64>();
            (plate.ink_name.as_str(), Area::new::<square_inch>(coverage / POINTS_PER_INCH.powi(2)))
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn plates(document: &Document, pages: impl IntoIterator<Item = usize>, dpi: NonZero<u32>) -> Result<impl Iterator<Item = Result<Separations, PageError>>, PdfError> {
    page_results(document, pages, move |engine, index, page| {
        let plates = render_separations(engine, index, dpi.get());
        let warnings = engine.take_structured_warnings();
        Ok(Separations { page: index, size: frame(page).1, plates: plates?, warnings })
    })
}
