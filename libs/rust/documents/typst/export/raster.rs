use core::alloc::Layout;
use core::iter;
use core::num::NonZero;

use itertools::Either;
use png::{ColorType, Compression, Encoder, PixelDimensions, SrgbRenderingIntent, Unit};
use tiny_skia::{BYTES_PER_PIXEL, IntRect, Pixmap, PremultipliedColorU8, Transform};
use typst::foundations::Bytes;
use typst::layout::{Abs, Axes, Sides, Size};
use typst::syntax::VirtualPath;
use typst_layout::Page;
use typst_render::RenderOptions;

use crate::TypstError;

// --- [MODULES] -------------------------------------------------------------------------

mod viewport;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default)]
pub struct Raster {
    pub fit: Option<Axes<NonZero<u32>>>,
    pub budget: Option<NonZero<u64>>,
    pub compression: Compression,
}

#[derive(Debug)]
pub struct Preview {
    pub mut(self) bounds: IntRect,
    pub mut(self) transform: Transform,
    pub mut(self) pixmap: Pixmap,
}

struct Projection {
    options: RenderOptions,
    size: Size,
    bleed: Sides<Abs>,
    pixels: Axes<u32>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Raster {
    pub(super) fn preview(self, path: &VirtualPath, number: NonZero<usize>, page: &Page, options: &RenderOptions, viewport: Option<IntRect>) -> Result<Option<Preview>, TypstError> {
        let projection = self.projection(path, page, options)?;
        let Axes { x: width, y: height } = projection.pixels;
        let bounds = match viewport {
            None => Some(IntRect::from_xywh(0, 0, width, height).ok_or_else(|| TypstError::Raster { path: path.clone(), page: number, width, height })?),
            Some(view) =>
                IntRect::from_ltrb(view.left().max(0), view.top().max(0), view.right().min(i32::try_from(width).unwrap_or(i32::MAX)), view.bottom().min(i32::try_from(height).unwrap_or(i32::MAX))),
        };
        bounds
            .map(|bounds| {
                let pixels = pixel_count(path, number, Axes::new(bounds.width(), bounds.height()))?;
                limit(path, pixels, self.budget)?;
                let (transform, pixmap) =
                    viewport::render(page, &projection, bounds).ok_or_else(|| TypstError::Raster { path: path.clone(), page: number, width: bounds.width(), height: bounds.height() })?;
                Ok(Preview { bounds, transform, pixmap })
            })
            .transpose()
    }

    pub(super) fn prepare(self, path: &VirtualPath, number: NonZero<usize>, page: &Page, options: &RenderOptions) -> Result<(RenderOptions, u128), TypstError> {
        let Projection { options, pixels, .. } = self.projection(path, page, options)?;
        Ok((options, pixel_count(path, number, pixels)?))
    }

    fn projection(self, path: &VirtualPath, page: &Page, options: &RenderOptions) -> Result<Projection, TypstError> {
        let bleed = match options {
            RenderOptions { render_bleed: true, .. } => page.bleed,
            _ => Sides::default(),
        };
        let size = page.frame.size() + bleed.sum_by_axis();
        let (density, pixels) = fit(size, options.pixel_per_pt.get(), self.fit);
        let native = density.cast::<f32>();
        (native.is_finite() && native > 0.0).ok_or_else(|| TypstError::Density { path: path.clone(), pixels_per_point: density })?;
        Ok(Projection { options: RenderOptions { pixel_per_pt: density.into(), ..*options }, size, bleed, pixels })
    }
}

impl Preview {
    pub fn changed_rows(&self, previous: Option<&Self>) -> impl Iterator<Item = ((u32, u32), &[PremultipliedColorU8])> {
        let stride = self.bounds.width().strict_cast::<usize>();
        let rows = iter::zip(0..self.bounds.height(), self.pixmap.pixels().chunks_exact(stride));
        match previous.filter(|before| (before.bounds, before.transform) == (self.bounds, self.transform)) {
            Some(previous) => Either::Left(
                rows.zip(previous.pixmap.pixels().chunks_exact(stride))
                    .filter(|((_, row), before)| row != before)
                    .flat_map(|((y, row), before)| changed_spans(before, row).map(move |(x, pixels)| ((x, y), pixels))),
            ),
            None => Either::Right(rows.map(|(y, row)| ((0, y), row))),
        }
    }
}

fn changed_spans<'row>(before: &[PremultipliedColorU8], row: &'row [PremultipliedColorU8]) -> impl Iterator<Item = (u32, &'row [PremultipliedColorU8])> {
    let mut pixels = iter::zip(before, row).map(|(before, after)| before == after).enumerate();
    iter::from_fn(move || {
        let (start, _) = pixels.find(|&(_, equal)| !equal)?;
        let end = pixels.find(|&(_, equal)| equal).map_or(row.len(), |(end, _)| end);
        Some((start.strict_cast::<u32>(), &row[start..end]))
    })
}

pub(super) fn encode(page: &Page, options: &RenderOptions, compression: Compression) -> Result<Bytes, png::EncodingError> {
    let pixmap = typst_render::render(page, options);
    let pixels_per_metre = (options.pixel_per_pt.get() * Abs::cm(100.0).to_pt()).round().to_int_saturating::<u32>();
    let mut data = Vec::new();
    let mut encoder = Encoder::new(&mut data, pixmap.width(), pixmap.height());
    encoder.set_color(ColorType::Rgba);
    encoder.set_source_srgb(SrgbRenderingIntent::RelativeColorimetric);
    encoder.set_pixel_dims(NonZero::new(pixels_per_metre).map(|density| PixelDimensions { xppu: density.get(), yppu: density.get(), unit: Unit::Meter }));
    encoder.set_compression(compression);
    let mut writer = encoder.write_header()?;
    writer.write_image_data(&pixmap.take_demultiplied())?;
    writer.finish()?;
    Ok(Bytes::new(data))
}

fn fit(size: Size, requested: f64, fit: Option<Axes<NonZero<u32>>>) -> (f64, Axes<u32>) {
    let points = size.map(Abs::to_pt);
    let native = points.map(f64::cast::<f32>);
    let fit = fit.filter(|_| requested.is_finite() && requested > 0.0).map(|axes| axes.map(NonZero::get));
    let preferred = fit.map_or(requested, |bounds| {
        let limits = bounds.zip_map(points, |pixels, length| f64::from(pixels) / length);
        requested.min(limits.x).min(limits.y)
    });
    let dimensions = |density: f32| native.map(|axis| projected(axis, density));
    let pixels = dimensions(preferred.cast::<f32>());
    match fit {
        Some(bounds) if pixels.x > bounds.x || pixels.y > bounds.y => {
            let limits = bounds.zip_map(native, |limit, length| f64::from(floor_f32(f64::from(limit))) / f64::from(length));
            let density = floor_f32(preferred.min(limits.x).min(limits.y));
            (f64::from(density), dimensions(density))
        }
        _ => (preferred, pixels),
    }
}

fn projected(points: f32, density: f32) -> u32 { (density * points).round().max(1.0).to_int_saturating::<u32>() }

fn floor_f32(value: f64) -> f32 {
    match value.cast::<f32>() {
        rounded if f64::from(rounded) > value => rounded.next_down(),
        rounded => rounded,
    }
}

fn pixel_count(path: &VirtualPath, page: NonZero<usize>, Axes { x: width, y: height }: Axes<u32>) -> Result<u128, TypstError> {
    let pixels = u128::from(width) * u128::from(height);
    IntRect::from_xywh(0, 0, width, height)
        .filter(|_| width <= i32::MAX.cast_unsigned() / BYTES_PER_PIXEL.strict_cast::<u32>())
        .and_then(|_| usize::try_from(pixels).ok())
        .and_then(|count| Layout::array::<PremultipliedColorU8>(count).ok())
        .map(|_| pixels)
        .ok_or_else(|| TypstError::Raster { path: path.clone(), page, width, height })
}

pub(super) fn limit(path: &VirtualPath, pixels: u128, budget: Option<NonZero<u64>>) -> Result<(), TypstError> {
    match budget {
        Some(budget) if pixels > u128::from(budget.get()) => Err(TypstError::Budget { path: path.clone(), pixels, budget }),
        _ => Ok(()),
    }
}
