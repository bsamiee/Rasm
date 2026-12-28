use core::num::NonZero;

use hayro_syntax::page::Page;
use image::{Pixel as _, Rgba};
use kurbo::{Affine, Point, Rect, Size};
use pdf_oxide::PdfDocument;
use pdf_oxide::extractors::warnings::Warning;
use pdf_oxide::rendering::{
    OutputSize, RenderOptions, SeparationPlate, TacReport, limit_total_area_coverage, render_output_size, render_separation, render_separations, render_separations_within_tac, tac_report,
};
use typed_floats::tf32::StrictlyPositiveFinite;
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
    pub mut(self) grid: OutputSize,
    pub mut(self) pixels_to_page: Affine,
    pub mut(self) plates: Vec<SeparationPlate>,
    pub mut(self) before_limit: Option<TacReport>,
    pub warnings: Vec<Warning>,
}

impl Separations {
    #[must_use]
    pub fn sample(&self, point: Point) -> Option<impl Iterator<Item = (&str, u8)>> {
        self.size.to_rect().contains(point).then_some(())?;
        let pixel = self.pixels_to_page.inverse() * point;
        let [x, y] = [pixel.x, pixel.y].map(f64::to_int_saturating::<u32>);
        (x < self.grid.width && y < self.grid.height).then_some(())?;
        let index = y as usize * self.grid.width as usize + x as usize;
        Some(self.plates.iter().map(move |plate| (plate.ink_name.as_str(), plate.data[index])))
    }

    pub fn ink_areas(&self, region: Rect) -> impl Iterator<Item = (&str, Area)> {
        let area = self.pixels_to_page.inverse().transform_rect_bbox(region.abs().intersect(self.size.to_rect()));
        let pixels = area.intersect(Size::new(f64::from(self.grid.width), f64::from(self.grid.height)).to_rect());
        let samples = |start: f64, end: f64, limit: u32| start.to_int_saturating::<u32>().min(limit)..end.ceil().to_int_saturating::<u32>().min(limit);
        let columns = samples(pixels.x0, pixels.x1, self.grid.width);
        let rows = samples(pixels.y0, pixels.y1, self.grid.height);
        let unit = self.pixels_to_page.determinant() / (POINTS_PER_INCH.powi(2) * f64::from(u8::MAX));
        self.plates.iter().map(move |plate| {
            let coverage = rows
                .clone()
                .map(|y| {
                    let row = y as usize * plate.width as usize;
                    let inks = &plate.data[row + columns.start as usize..row + columns.end as usize];
                    let ink = match inks {
                        [] => 0.0,
                        [single] => f64::from(*single) * pixels.width(),
                        [first, full @ .., last] => {
                            let left = f64::from(columns.start) + 1.0 - pixels.x0;
                            let right = pixels.x1 - f64::from(columns.end - 1);
                            let middle = full.iter().copied().map(u64::from).sum::<u64>() as f64;
                            left.mul_add(f64::from(*first), right.mul_add(f64::from(*last), middle))
                        }
                    };
                    ink * (pixels.y1.min(f64::from(y) + 1.0) - pixels.y0.max(f64::from(y)))
                })
                .sum::<f64>();
            (plate.ink_name.as_str(), Area::new::<square_inch>(coverage * unit))
        })
    }

    pub fn limit(&mut self, percent: f32) -> Result<[TacReport; 2], PdfError> {
        let before = tac_report(&self.plates, percent, false)?;
        let after = before
            .exceeds_limit()
            .then(|| {
                limit_total_area_coverage(&mut self.plates, percent)?;
                tac_report(&self.plates, percent, false)
            })
            .transpose()?;
        self.before_limit = Some(before);
        Ok([before, after.unwrap_or(before)])
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub enum Output<'ink> {
    #[default]
    All,
    Ink(&'ink str),
    Limited(StrictlyPositiveFinite),
}

impl Output<'_> {
    pub fn pages(self, document: &Document, pages: impl IntoIterator<Item = usize>, dpi: NonZero<u32>) -> Result<impl Iterator<Item = Result<Separations, PageError>>, PdfError> {
        page_results(document, pages, move |engine, index, page| self.render(engine, index, page, dpi))
    }

    pub fn page(self, document: &Document, index: usize, dpi: NonZero<u32>) -> Result<Separations, PdfError> {
        let page = document.page(index)?;
        self.render(&document.engine()?, index, page, dpi)
    }

    fn render(self, engine: &PdfDocument, page: usize, source: &Page<'_>, dpi: NonZero<u32>) -> Result<Separations, PdfError> {
        let rendered = match self {
            Self::All => render_separations(engine, page, dpi.get()).map(|plates| (plates, None)),
            Self::Ink(name) => render_separation(engine, page, name, dpi.get()).map(|plate| (vec![plate], None)),
            Self::Limited(limit) => render_separations_within_tac(engine, page, dpi.get(), limit.get()).map(|(plates, report)| (plates, Some(report))),
        };
        let exposure = rendered.map_err(PdfError::from).and_then(|(plates, before_limit)| {
            let grid = plate_grid(engine, page, dpi, &plates)?;
            Ok((plates, before_limit, grid))
        });
        let warnings = engine.take_structured_warnings();
        let (plates, before_limit, grid) = exposure?;
        let (transform, size) = frame(source);
        let pixels_to_page = Affine::scale(transform.determinant().abs().sqrt() / f64::from(grid.scale));
        Ok(Separations { page, size, grid, pixels_to_page, plates, before_limit, warnings })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn plate_grid(engine: &PdfDocument, page: usize, dpi: NonZero<u32>, plates: &[SeparationPlate]) -> Result<OutputSize, PdfError> {
    let first = plates.first().ok_or(PdfError::PlateScale { page, dpi })?;
    let extent = (first.width, first.height);
    let mut options = RenderOptions::with_dpi(dpi.get()).as_raw();
    options.max_output_pixels /= plates.len() as u64;
    let grid = render_output_size(engine, page, &options)?;
    let actual = match (grid.width, grid.height) {
        planned if planned == extent => grid,
        planned => {
            let spots = engine.get_page_inks_deep(page)?.len() as u64;
            let lanes = 1 + spots / u64::from(Rgba::<u8>::CHANNEL_COUNT);
            let budget = options.max_output_pixels;
            options.max_output_pixels = match planned.cmp(&extent) {
                core::cmp::Ordering::Less => budget.saturating_mul(lanes),
                _ => budget / lanes,
            };
            render_output_size(engine, page, &options)?
        }
    };
    ((actual.width, actual.height) == extent && actual.scale.is_normal()).then_some(actual).ok_or(PdfError::PlateScale { page, dpi })
}
