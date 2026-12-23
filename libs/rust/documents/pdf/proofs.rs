use core::cell::LazyCell;
use core::num::NonZero;
use core::{iter, ptr};

use color::{AlphaColor, Srgb, palette};
use derive_where::derive_where;
use hayro::vello_cpu::{PixmapMut, RasterizerSettings, RenderContext, Resources, TargetInit};
use hayro::{RenderCache, RenderSettings, render_into};
use hayro_interpret::InterpreterSettings;
use hayro_svg::SvgRenderSettings;
use hayro_syntax::page::Page;
use image::buffer::ConvertBuffer as _;
use image::{ImageError, Pixel, RgbImage, Rgba, RgbaImage};
use image_compare::{Algorithm, Similarity};
use kurbo::{Affine, Point, Rect, Vec2};
use moxcms::{ColorProfile, Layout, RenderingIntent, TransformOptions};
use rasm_drawing::Resolution;
use uom::si::linear_number_density::per_inch;
use validated::Validated;
use vello_common::pixmap::unpremultiply_rgba8;

use crate::conformance::OutputIntent;
use crate::document::frame;
use crate::{Document, PdfError, Subject};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub enum Appearance {
    Screen { background: AlphaColor<Srgb> },
    Press { intent: OutputIntent, rendering: RenderingIntent },
}

#[derive(Clone)]
#[derive_where(Debug)]
pub struct Raster {
    pub resolution: Resolution,
    pub appearance: Option<Appearance> = None,

    pub tile: NonZero<u16> = NonZero::new(4096).unwrap(),
    #[derive_where(skip(Debug))]
    pub interpreter: Option<InterpreterSettings> = None,
    #[derive_where(skip(Debug))]
    pub render_settings: Option<RenderSettings> = None,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RENDERING]

pub fn render(document: &Document, index: usize, raster: &Raster) -> Result<RgbaImage, PdfError> { render_window(document, index, raster, None).map(|(image, _)| image) }

pub fn render_window(document: &Document, index: usize, raster: &Raster, area: Option<Rect>) -> Result<(RgbaImage, Point), PdfError> {
    let page = document.page(index)?;
    let (frame, paper) = frame(page);
    let density = per_point(raster.resolution);
    let window = match area.map(|area| area.abs().intersect(paper.to_rect()).scale_from_origin(density)) {
        Some(window) if window.is_zero_area() => Rect::ZERO,
        Some(window) => window.expand(),
        None => (paper * density).ceil().to_rect(),
    };
    let origin = window.origin();

    let [width, height] = [window.width(), window.height()].map(f64::to_int_saturating::<u64>);
    let refused = || PdfError::Raster { width, height };
    let [columns, rows] = [width, height].try_map(|side| side.checked_cast::<u32>().ok_or_else(refused))?;
    let channels = <Rgba<u8> as Pixel>::CHANNEL_COUNT;
    let length = width.checked_mul(height).and_then(|pixels| pixels.checked_mul(u64::from(channels))).and_then(|length| usize::try_from(length).ok()).ok_or_else(refused)?;
    let mut image = RgbaImage::from_raw(columns, rows, zeroed(length)?).ok_or_else(refused)?;

    (!image.is_empty()).then(|| render_tiles(page, raster, &mut image, frame.then_scale(density).then_translate(-origin.to_vec2()))).transpose()?;
    Ok((image, origin))
}

fn render_tiles(page: &Page<'_>, raster: &Raster, image: &mut RgbaImage, placement: Affine) -> Result<(), PdfError> {
    let (background, proof) = match &raster.appearance {
        None => (palette::css::WHITE, None),
        Some(Appearance::Screen { background }) => (*background, None),
        Some(Appearance::Press { intent, rendering }) => {
            let screen = ColorProfile::new_srgb();
            let press = &*intent.profile;
            let options = TransformOptions { rendering_intent: *rendering, ..TransformOptions::default() };
            let display = TransformOptions { rendering_intent: RenderingIntent::RelativeColorimetric, ..options };
            (
                palette::css::WHITE,
                Some([(&screen, press, options), (press, &screen, display)].try_map(|(source, target, settings)| source.create_transform_8bit(Layout::Rgba, target, Layout::Rgba, settings))?),
            )
        }
    };

    let layout = image.sample_layout();
    let (columns, rows) = image.dimensions();
    let tile = raster.tile.get();
    let side = |origin: u32, extent: u32| (extent - origin).saturating_cast::<u16>().min(tile);
    let positions = |extent: u32| (0..extent).step_by(usize::from(tile));
    let cache = RenderCache::new();
    let default_interpreter = LazyCell::new(InterpreterSettings::default);
    let interpreter = raster.interpreter.as_ref().unwrap_or_else(|| &default_interpreter);
    let render_settings = raster.render_settings.unwrap_or_default();
    let mut context = RenderContext::new(side(0, columns), side(0, rows));
    let mut resources = Resources::new();
    let mut press_samples = Vec::new();
    let mut render = |x, y, pixels: &mut [u8]| {
        let [across, down] = [side(x, columns), side(y, rows)];
        let pixmap = PixmapMut::new(across, down, pixels).ok_or(PdfError::Raster { width: across.into(), height: down.into() })?;
        context.reset_and_resize(across, down);
        render_into(page, &cache, interpreter, &render_settings, &mut context, placement.then_translate(-Vec2::new(f64::from(x), f64::from(y))));
        context.flush();
        context.render_with(pixmap, &mut resources, RasterizerSettings { target_init: TargetInit::Clear(background), ..RasterizerSettings::default() });
        (background.split().1 < 1.0).then(|| unpremultiply_rgba8(pixels));
        proof
            .as_ref()
            .map(|[forward, back]| {
                press_samples.resize(pixels.len(), 0);
                forward.transform(pixels, &mut press_samples)?;
                back.transform(&press_samples, pixels)
            })
            .transpose()?;
        Ok::<_, PdfError>(())
    };

    let row_bytes = layout.height_stride;
    let tile_bytes = usize::from(tile) * layout.width_stride;
    let band_height = usize::from(side(0, rows));
    let mut bands = iter::zip(positions(rows), image.as_flat_samples_mut().samples.chunks_mut(row_bytes * band_height));
    let mut staged = |y, band: &mut [u8], scratch: &mut [u8]| {
        iter::zip(positions(columns), (0..row_bytes).step_by(tile_bytes)).try_for_each(|(x, offset)| {
            let run = usize::from(side(x, columns)) * layout.width_stride;
            let pixels = &mut scratch[..usize::from(side(y, rows)) * run];
            render(x, y, pixels)?;
            iter::zip(band.chunks_exact_mut(row_bytes), pixels.chunks_exact(run)).for_each(|(row, samples)| row[offset..][..run].copy_from_slice(samples));
            Ok(())
        })
    };
    match columns {
        columns if columns <= u32::from(tile) => bands.try_for_each(|(y, pixels)| render(0, y, pixels)),
        _ => {
            let mut scratch = zeroed(tile_bytes * band_height)?;
            bands.try_for_each(|(y, band)| staged(y, band, &mut scratch))
        }
    }
}

fn zeroed(length: usize) -> Result<Vec<u8>, ImageError> {
    let mut pixels = Vec::new();
    pixels.try_reserve_exact(length).map_err(|source| ImageError::IoError(std::io::Error::other(source)))?;
    pixels.resize(length, 0);
    Ok(pixels)
}

pub(crate) fn per_point(resolution: Resolution) -> f64 { resolution.get::<per_inch>() / 72.0 }

pub fn svg(document: &Document, index: usize, background: AlphaColor<Srgb>, interpreter: &InterpreterSettings) -> Result<String, PdfError> {
    document.page(index).map(|sheet| hayro_svg::convert(sheet, &hayro_svg::RenderCache::new(), interpreter, &SvgRenderSettings { bg_color: background.to_rgba8().to_u8_array() }))
}

// --- [COMPARISON]

pub fn compare(pages: [(&Document, usize); 2], raster: &Raster, algorithm: &Algorithm) -> Result<Similarity, PdfError> {
    let rendered = |part: usize, (document, index): (&Document, usize)| Validated::from(render(document, index, raster).map(|image| image.convert()).map_err(|error| (Subject::Part(part), error)));
    let similarity = |first: &RgbImage, second: &RgbImage| image_compare::rgb_similarity_structure(algorithm, first, second).map_err(PdfError::from);
    let [before, after] = pages;
    match rendered(0, before) {
        Validated::Good(first) if before.1 == after.1 && ptr::eq(before.0.as_ref(), after.0.as_ref()) => similarity(&first, &first),
        first => first.map2(rendered(1, after), |first, second| similarity(&first, &second)).ok()?,
    }
}
