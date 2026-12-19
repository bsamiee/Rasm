use core::cell::LazyCell;
use core::num::NonZero;
use core::{alloc, ptr};

use color::{AlphaColor, Srgb, palette};
use derive_where::derive_where;
use hayro::vello_cpu::{Pixmap, RasterizerSettings, RenderContext, Resources, TargetInit};
use hayro::{RenderCache, RenderSettings, render_into};
use hayro_interpret::{InterpreterSettings, TransformExt as _};
use hayro_svg::SvgRenderSettings;
use hayro_syntax::object::dict::keys::USER_UNIT;
use hayro_syntax::page::Page;
use image::buffer::ConvertBuffer as _;
use image::flat::SampleLayout;
use image::{FlatSamples, GenericImage as _, ImageError, Pixel, RgbImage, Rgba, RgbaImage};
use image_compare::{Algorithm, Similarity};
use kurbo::{Affine, Size};
use moxcms::{ColorProfile, Layout, RenderingIntent, TransformOptions};
use rasm_drawing::Resolution;
use uom::si::linear_number_density::per_inch;
use validated::Validated;
use vello_common::pixmap::unpremultiply_rgba8;

use crate::conformance::OutputIntent;
use crate::{Document, PdfError, Subject};

// --- [MODELS] --------------------------------------------------------------------------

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

pub fn render(document: &Document, index: usize, raster: &Raster) -> Result<RgbaImage, PdfError> {
    let page = document.page(index)?;
    let (frame, paper) = frame(page);
    let density = per_point(raster.resolution);
    let [width, height] = [paper.width, paper.height].map(|side| (side * density).ceil().to_int_saturating::<u64>());
    let [columns, rows] = [width, height]
        .try_map(|side| u32::try_from(side).ok())
        .filter(|&[columns, rows]| alloc::Layout::array::<Rgba<u8>>((u64::from(columns) * u64::from(rows)).saturating_cast()).is_ok())
        .ok_or(PdfError::Raster { width, height })?;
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
    let tile = raster.tile.get();
    let side = |origin: u32, extent: u32| (extent - origin).saturating_cast::<u16>().min(tile);
    let cache = RenderCache::new();
    let default_interpreter = LazyCell::new(InterpreterSettings::default);
    let interpreter = raster.interpreter.as_ref().unwrap_or_else(|| &default_interpreter);
    let render_settings = raster.render_settings.unwrap_or_default();
    let placement = Affine::scale(density) * frame;
    let mut context = RenderContext::new(side(0, columns), side(0, rows));
    let mut pixmap = Pixmap::new(context.width(), context.height());
    let mut resources = Resources::new();
    let mut image = RgbaImage::new(columns, rows);
    let mut press_samples = Vec::new();
    (0..rows).step_by(usize::from(tile)).flat_map(|y| (0..columns).step_by(usize::from(tile)).map(move |x| (x, y))).try_for_each(|(x, y)| {
        let [across, down] = [side(x, columns), side(y, rows)];
        context.reset_and_resize(across, down);
        render_into(page, &cache, interpreter, &render_settings, &mut context, Affine::translate((-f64::from(x), -f64::from(y))) * placement);
        context.flush();
        pixmap.resize(across, down);
        context.render_with(&mut pixmap, &mut resources, RasterizerSettings { target_init: TargetInit::Clear(background), ..RasterizerSettings::default() });
        pixmap.may_have_transparency().then(|| unpremultiply_rgba8(pixmap.data_as_u8_slice_mut()));
        let pixels = pixmap.data_as_u8_slice_mut();
        proof
            .as_ref()
            .map(|[forward, back]| {
                press_samples.resize(pixels.len(), 0);
                forward.transform(pixels, &mut press_samples)?;
                back.transform(&press_samples, pixels)
            })
            .transpose()?;
        let samples = FlatSamples { samples: pixels, layout: SampleLayout::row_major_packed(<Rgba<u8> as Pixel>::CHANNEL_COUNT, across.into(), down.into()), color_hint: None };
        image.copy_from(&samples.as_view::<Rgba<u8>>().map_err(ImageError::from)?, x, y).map_err(PdfError::from)
    })?;
    Ok(image)
}

pub fn svg(document: &Document, index: usize, background: AlphaColor<Srgb>, interpreter: &InterpreterSettings) -> Result<String, PdfError> {
    document.page(index).map(|sheet| hayro_svg::convert(sheet, &hayro_svg::RenderCache::new(), interpreter, &SvgRenderSettings { bg_color: background.to_rgba8().to_u8_array() }))
}

pub fn compare(pages: [(&Document, usize); 2], raster: &Raster, algorithm: &Algorithm) -> Result<Similarity, PdfError> {
    let rendered = |part: usize, (document, index): (&Document, usize)| Validated::from(render(document, index, raster).map(|image| image.convert()).map_err(|error| (Subject::Part(part), error)));
    let similarity = |first: &RgbImage, second: &RgbImage| image_compare::rgb_similarity_structure(algorithm, first, second).map_err(PdfError::from);
    let [before, after] = pages;
    match rendered(0, before) {
        Validated::Good(first) if before.1 == after.1 && ptr::eq(before.0.as_ref(), after.0.as_ref()) => similarity(&first, &first),
        first => first.map2(rendered(1, after), |first, second| similarity(&first, &second)).ok().map_err(PdfError::Refused)?,
    }
}

pub(crate) fn per_point(resolution: Resolution) -> f64 { resolution.get::<per_inch>() / 72.0 }

pub(crate) fn frame(page: &Page<'_>) -> (Affine, Size) {
    let unit = page.raw().get::<f64>(USER_UNIT).filter(|unit| unit.is_normal() && unit.is_sign_positive()).unwrap_or(1.0);
    let (width, height) = page.render_dimensions();
    (Affine::scale(unit) * page.initial_transform(true).to_kurbo(), Size::new(f64::from(width) * unit, f64::from(height) * unit))
}
