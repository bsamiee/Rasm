use core::num::NonZero;

use kurbo::{Affine, Point, Rect, Size};
use pdf_oxide::PdfDocument;
use pdf_oxide::extractors::warnings::Warning;
use pdf_oxide::rendering::{
    DEFAULT_MAX_OUTPUT_PIXELS, RenderOptions, SeparationPlate, TacReport, limit_total_area_coverage, render_output_size, render_separation, render_separations, tac_report,
};
use uom::si::area::square_inch;
use uom::si::f64::Area;

use crate::document::POINTS_PER_INCH;
use crate::extraction::page_results;
use crate::{Document, PageError, PdfError, frame};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Separations {
    pub mut(self) page: usize,
    pub mut(self) size: Size,
    pub mut(self) pixels_to_page: Affine,
    pub mut(self) plates: Vec<SeparationPlate>,
    pub warnings: Vec<Warning>,
}

impl Separations {
    pub fn sample(&self, point: Point) -> Option<impl Iterator<Item = (&str, u8)>> {
        self.size.to_rect().contains(point).then(|| {
            let pixel = self.pixels_to_page.inverse() * point;
            let [x, y] = [pixel.x, pixel.y].map(f64::to_int_saturating::<usize>);
            self.plates.iter().filter_map(move |plate| {
                let width = plate.width as usize;
                (x < width).then_some(())?;
                let sample = plate.data.get(y.checked_mul(width)?.checked_add(x)?)?;
                Some((plate.ink_name.as_str(), *sample))
            })
        })
    }

    pub fn ink_areas(&self, region: Rect) -> impl Iterator<Item = (&str, Area)> {
        let pixels = self.pixels_to_page.inverse().transform_rect_bbox(region.intersect(self.size.to_rect()));
        let unit = self.pixels_to_page.determinant() / (POINTS_PER_INCH.powi(2) * f64::from(u8::MAX));
        self.plates.iter().map(move |plate| {
            let samples = |start: f64, end: f64, limit: u32| {
                start.to_int_saturating::<u32>().min(limit)..end.ceil().to_int_saturating::<u32>().min(limit)
            };
            let rows = samples(pixels.y0, pixels.y1, plate.height);
            let columns = samples(pixels.x0, pixels.x1, plate.width);
            let coverage = rows.map(|y| {
                let row = y as usize * plate.width as usize;
                let inks = &plate.data[row + columns.start as usize..row + columns.end as usize];
                let ink = match inks {
                    [] => 0.,
                    [single] => f64::from(*single) * pixels.width(),
                    [first, full @ .., last] => {
                        let left = f64::from(columns.start) + 1. - pixels.x0;
                        let right = pixels.x1 - f64::from(columns.end - 1);
                        f64::from(*first) * left + full.iter().copied().map(u64::from).sum::<u64>() as f64 + f64::from(*last) * right
                    }
                };
                ink * (pixels.y1.min(f64::from(y) + 1.) - pixels.y0.max(f64::from(y)))
            }).sum::<f64>();
            (plate.ink_name.as_str(), Area::new::<square_inch>(coverage * unit))
        })
    }

    pub fn limit(&mut self, percent: f32) -> Result<[TacReport; 2], PdfError> {
        let before = tac_report(&self.plates, percent, false)?;
        match before.exceeds_limit() {
            false => Ok([before; 2]),
            true => {
                limit_total_area_coverage(&mut self.plates, percent)?;
                Ok([before, tac_report(&self.plates, percent, false)?])
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn plates(document: &Document, pages: impl IntoIterator<Item = usize>, dpi: NonZero<u32>) -> Result<impl Iterator<Item = Result<Separations, PageError>>, PdfError> {
    page_results(document, pages, move |engine, index, page| rendered(engine, index, frame(page).1, dpi, None))
}

pub(super) fn plate(document: &Document, index: usize, name: &str, dpi: NonZero<u32>) -> Result<Separations, PdfError> {
    rendered(&document.engine()?, index, frame(document.page(index)?).1, dpi, Some(name))
}

fn rendered(engine: &PdfDocument, page: usize, size: Size, dpi: NonZero<u32>, ink: Option<&str>) -> Result<Separations, PdfError> {
    let rendered = match ink {
        Some(name) => render_separation(engine, page, name, dpi.get()).map(|plate| vec![plate]),
        None => render_separations(engine, page, dpi.get()),
    };
    let warnings = engine.take_structured_warnings();
    let plates = rendered?;
    let mut options = RenderOptions::with_dpi(dpi.get()).as_raw();
    options.max_output_pixels = DEFAULT_MAX_OUTPUT_PIXELS / plates.len().max(1) as u64;
    let grid = render_output_size(engine, page, &options)?;
    let pitch = f64::from(engine.page_user_unit(page)?) / f64::from(grid.scale);
    let pixels_to_page = match plates.first() {
        Some(plate) if (grid.width, grid.height) != (plate.width, plate.height) => return Err(PdfError::PlateScale { page, dpi }),
        _ => Affine::scale(pitch),
    };
    Ok(Separations { page, size, pixels_to_page, plates, warnings })
}
