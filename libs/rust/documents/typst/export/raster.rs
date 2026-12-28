use core::alloc::Layout;
use core::iter;
use core::num::NonZero;

use itertools::Either;
use png::{ColorType, Compression, Encoder, PixelDimensions, SrgbRenderingIntent, Unit};
use tiny_skia::{BYTES_PER_PIXEL, IntRect, PixmapRef, PremultipliedColorU8};
use typst::foundations::Bytes;
use typst::layout::{Abs, Axes};
use typst::syntax::VirtualPath;
use typst_layout::Page;
use typst_render::RenderOptions;

use crate::TypstError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default)]
pub struct Raster {
    pub fit: Option<Axes<NonZero<u32>>>,
    pub budget: Option<NonZero<u64>>,
    pub compression: Compression,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Raster {
    pub(super) fn prepare(self, path: &VirtualPath, number: NonZero<usize>, page: &Page, options: &RenderOptions) -> Result<(RenderOptions, u128), TypstError> {
        let (density, size) = projection(page, options, self.fit);
        let pixels = pixel_count(path, number, density, size)?;
        Ok((RenderOptions { pixel_per_pt: density.into(), ..*options }, pixels))
    }
}

pub fn changed_rows<'current>(previous: Option<PixmapRef<'_>>, current: PixmapRef<'current>) -> impl Iterator<Item = ((u32, u32), &'current [PremultipliedColorU8])> {
    let (width, height) = (current.width(), current.height());
    let stride = width.strict_cast::<usize>() * BYTES_PER_PIXEL;
    let rows = iter::zip(0..height, current.data().chunks_exact(stride));
    match previous.filter(|pixmap| (pixmap.width(), pixmap.height()) == (width, height)) {
        Some(previous) => Either::Left(
            rows.zip(previous.data().chunks_exact(stride))
                .filter(|((_, row), before)| row != before)
                .flat_map(|((y, row), before)| changed_spans(bytemuck::cast_slice(before), bytemuck::cast_slice(row)).map(move |(x, pixels)| ((x, y), pixels))),
        ),
        None => Either::Right(rows.map(|(y, row)| ((0, y), bytemuck::cast_slice(row)))),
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

pub(super) fn pixels(path: &VirtualPath, number: NonZero<usize>, page: &Page, options: &RenderOptions) -> Result<u128, TypstError> {
    Raster::default().prepare(path, number, page, options).map(|(_, pixels)| pixels)
}

fn projection(page: &Page, options: &RenderOptions, fit: Option<Axes<NonZero<u32>>>) -> (f64, Axes<u32>) {
    let points = match options.render_bleed {
        true => page.frame.size() + page.bleed.sum_by_axis(),
        false => page.frame.size(),
    }
    .map(Abs::to_pt);
    let native = points.map(f64::cast::<f32>);
    let requested = options.pixel_per_pt.get();
    let fit = fit.filter(|_| requested.is_finite() && requested > 0.0).map(|axes| axes.map(NonZero::get));
    let preferred = fit.map_or(requested, |bounds| {
        let limits = bounds.zip_map(points, |pixels, points| f64::from(pixels) / points);
        requested.min(limits.x).min(limits.y)
    });
    let dimensions = |density: f32| native.map(|axis| (density * axis).round().max(1.0).to_int_saturating::<u32>());
    let size = dimensions(preferred.cast::<f32>());
    match fit {
        Some(bounds) if size.x > bounds.x || size.y > bounds.y => {
            let limits = bounds.zip_map(native, |pixels, points| f64::from(floor_f32(f64::from(pixels))) / f64::from(points));
            let density = floor_f32(preferred.min(limits.x).min(limits.y));
            (f64::from(density), dimensions(density))
        }
        _ => (preferred, size),
    }
}

fn floor_f32(value: f64) -> f32 {
    match value.cast::<f32>() {
        rounded if f64::from(rounded) > value => rounded.next_down(),
        rounded => rounded,
    }
}

fn pixel_count(path: &VirtualPath, page: NonZero<usize>, pixels_per_point: f64, Axes { x: width, y: height }: Axes<u32>) -> Result<u128, TypstError> {
    let density = pixels_per_point.cast::<f32>();
    (density.is_finite() && density > 0.0).ok_or_else(|| TypstError::Density { path: path.clone(), pixels_per_point })?;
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
