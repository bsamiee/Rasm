use core::alloc::Layout;
use core::cell::LazyCell;
use core::mem;
use core::num::NonZero;
use std::io::{self, Write as _};
use std::path::Path;

use cap_std::fs::Dir;
use cap_tempfile::TempFile;
use indexmap::IndexMap;
use jiff::ZonedDateTime;
use jiff::tz::TimeZone;
use png::{ColorType, Compression, Encoder, PixelDimensions, SrgbRenderingIntent, Unit};
use rayon::iter::{IndexedParallelIterator, IntoParallelIterator, ParallelIterator as _};
use typst::foundations::{Bytes, Datetime};
use typst::layout::{Abs, Axes, Size};
use typst::model::PagedFormat;
use typst::syntax::VirtualPath;
use typst::utils::hash128;
use typst_bundle::{Bundle, BundleDocument, BundleFile, BundleOptions, VirtualFs};
use typst_html::{HtmlDocument, HtmlOptions};
use typst_kit::diagnostics::DiagnosticWorld;
use typst_layout::{Page, PagedDocument};
use typst_pdf::Timestamp;
use typst_render::RenderOptions;
use validated::Validated;

use crate::TypstError;
use crate::diagnostics::typst_error;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default)]
pub struct Raster {
    pub fit: Option<Axes<NonZero<u32>>>,
    pub budget: Option<NonZero<u64>>,
    pub compression: Compression,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct File {
    pub path: VirtualPath,
    pub bytes: Bytes,
}

#[derive(Debug)]
pub struct Export<I> {
    pub cache: IndexMap<VirtualPath, u128>,
    pub removed: Vec<VirtualPath>,
    pub files: I,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn paged(
    world: &dyn DiagnosticWorld,
    document: &PagedDocument,
    format: PagedFormat,
    options: &BundleOptions,
    raster: &Raster,
    prior: &IndexMap<VirtualPath, u128>,
) -> Validated<Export<impl IndexedParallelIterator<Item = Result<File, TypstError>>>, TypstError> {
    enum Rendition<'page> {
        Pdf,
        Svg(&'page Page),
        Png(NonZero<usize>, &'page Page, RenderOptions),
    }
    let main = world.main().get().vpath();
    let identity = LazyCell::new(|| match format {
        PagedFormat::Pdf => hash128(&(document, &options.pdf)),
        PagedFormat::Svg => hash128(&options.svg),
        PagedFormat::Png => hash128(&mem::discriminant(&raster.compression)),
    });
    let limit = match format {
        PagedFormat::Pdf => 1,
        PagedFormat::Svg | PagedFormat::Png => document.pages().len(),
    };
    let fit_rendering = |bounds: Size| {
        let density = options.png.pixel_per_pt.get();
        let fitted = raster.fit.map_or(density, |fit| {
            let axes = fit.zip_map(bounds, |pixels, points| f64::from(pixels.get()) / points.to_pt());
            density.min(axes.x).min(axes.y)
        });
        RenderOptions { pixel_per_pt: fitted.into(), ..options.png }
    };
    let mut cache = IndexMap::new();
    let mut changed = Vec::new();
    let pixels = document
        .pages()
        .iter()
        .enumerate()
        .map(|(index, page)| (NonZero::<usize>::MIN.strict_add(index), page))
        .filter(|(number, _)| options.pdf.page_ranges.as_ref().is_none_or(|ranges| ranges.includes_page(*number)))
        .take(limit)
        .filter_map(|(number, page)| {
            let (path, hash, rendition, area) = match format {
                PagedFormat::Pdf => (main.with_extension("pdf"), *identity, Rendition::Pdf, None),
                PagedFormat::Svg => (main.with_extension(&format!("{number}.svg")), hash128(&(page, *identity)), Rendition::Svg(page), None),
                PagedFormat::Png => {
                    let bounds = extent(page, &options.png);
                    let rendering = fit_rendering(bounds);
                    let area = pixel_count(main, number, bounds, &rendering);
                    (main.with_extension(&format!("{number}.png")), hash128(&(page, &rendering, *identity)), Rendition::Png(number, page, rendering), Some(area))
                }
            };
            changed.extend((prior.get(&path) != Some(&hash)).then(|| (path.clone(), rendition)));
            cache.insert(path, hash);
            area
        });
    let budget = within_budget(main, pixels, raster.budget);
    let removed = prior.keys().filter(|&path| !cache.contains_key(path)).cloned().collect();
    let files = changed.into_par_iter().map(move |(path, rendition)| {
        let bytes = match rendition {
            Rendition::Pdf => typst_pdf::pdf(document, &options.pdf).map(Bytes::new).map_err(|diagnostics| typst_error(world, &diagnostics)),
            Rendition::Svg(page) => Ok(Bytes::from_string(typst_svg::svg(page, &options.svg))),
            Rendition::Png(number, page, rendering) => {
                let pixmap = typst_render::render(page, &rendering);
                let pixels_per_metre = (rendering.pixel_per_pt.get() * Abs::cm(100.0).to_pt()).round().to_int_saturating::<u32>();
                let mut data = Vec::new();
                let mut encoder = Encoder::new(&mut data, pixmap.width(), pixmap.height());
                encoder.set_color(ColorType::Rgba);
                encoder.set_source_srgb(SrgbRenderingIntent::RelativeColorimetric);
                encoder.set_pixel_dims(NonZero::new(pixels_per_metre).map(|density| PixelDimensions { xppu: density.get(), yppu: density.get(), unit: Unit::Meter }));
                encoder.set_compression(raster.compression);
                let image = try bikeshed Result<_, png::EncodingError> {
                    let mut writer = encoder.write_header()?;
                    writer.write_image_data(&pixmap.take_demultiplied())?;
                    writer.finish()?;
                    Bytes::new(data)
                };
                image.map_err(|source| TypstError::Encode { path: main.clone(), page: number, source })
            }
        }?;
        Ok(File { path, bytes })
    });
    budget.map(|()| Export { cache, removed, files })
}

pub fn html(world: &dyn DiagnosticWorld, document: &HtmlDocument, options: &HtmlOptions) -> Result<Bytes, TypstError> {
    typst_html::html(document, options).map(Bytes::from_string).map_err(|diagnostics| typst_error(world, &diagnostics))
}

#[must_use]
pub fn bundle(world: &dyn DiagnosticWorld, bundle: &Bundle, options: &BundleOptions, budget: Option<NonZero<u64>>) -> Validated<VirtualFs, TypstError> {
    let pixels = bundle
        .files
        .iter()
        .filter_map(|(path, file)| match file {
            BundleFile::Document(BundleDocument::Paged(document, extras)) if extras.format == PagedFormat::Png => Some((path, document)),
            _ => None,
        })
        .flat_map(|(path, document)| {
            document.pages().iter().enumerate().map(move |(index, page)| pixel_count(path, NonZero::<usize>::MIN.strict_add(index), extent(page, &options.png), &options.png))
        });
    within_budget(world.main().get().vpath(), pixels, budget)
        .ok()
        .map_or_else(Validated::Fail, |()| typst_bundle::export(bundle, options).map_err(|diagnostics| typst_error(world, &diagnostics)).into())
}

#[must_use]
pub fn write<I>(directory: &Dir, files: I) -> Validated<(), TypstError>
where I: IntoParallelIterator<Item = Result<File, TypstError>> {
    files
        .into_par_iter()
        .map(|file| {
            let File { path, bytes } = file?;
            let written = try bikeshed io::Result<()> {
                let target = path.realize(Path::new(".")).map_err(io::Error::other)?;
                let name = target.file_name().ok_or(io::ErrorKind::InvalidInput)?;
                let parent = target.parent().ok_or(io::ErrorKind::InvalidInput)?;
                directory.create_dir_all(parent)?;
                let output = directory.open_dir(parent)?;
                let mut pending = TempFile::new(&output)?;
                pending.write_all(&bytes)?;
                pending.replace(name)?
            };
            written.map_err(|source| TypstError::Write { path, source })
        })
        .collect()
}

#[must_use]
pub fn timestamp(now: &ZonedDateTime) -> Option<Timestamp> {
    let now = now.with_time_zone(TimeZone::UTC);
    Datetime::from_ymd_hms(i32::from(now.year()), now.month().cast_unsigned(), now.day().cast_unsigned(), now.hour().cast_unsigned(), now.minute().cast_unsigned(), now.second().cast_unsigned())
        .map(Timestamp::new_utc)
}

// --- [RASTER]

fn extent(page: &Page, options: &RenderOptions) -> Size {
    match options {
        RenderOptions { render_bleed: true, .. } => page.frame.size() + page.bleed.sum_by_axis(),
        RenderOptions { render_bleed: false, .. } => page.frame.size(),
    }
}

fn pixel_count(path: &VirtualPath, number: NonZero<usize>, bounds: Size, options: &RenderOptions) -> Result<u128, TypstError> {
    let density = options.pixel_per_pt.get().cast::<f32>();
    let size = bounds.map(|axis| (density * axis.to_pt().cast::<f32>()).round().max(1.0).to_int_saturating::<u32>());
    let pixels = u128::from(size.x) * u128::from(size.y);
    let refused = || TypstError::Raster { path: path.clone(), page: number, width: size.x, height: size.y };
    (size.x <= i32::MAX.cast_unsigned() / 4).ok_or_else(refused)?;
    let count = usize::try_from(pixels).map_err(|_| refused())?;
    Layout::array::<[u8; 4]>(count).map(|_| pixels).map_err(|_| refused())
}

fn within_budget<I>(path: &VirtualPath, pixels: I, budget: Option<NonZero<u64>>) -> Validated<(), TypstError>
where I: IntoIterator<Item = Result<u128, TypstError>> {
    match (pixels.into_iter().sum::<Validated<u128, _>>(), budget) {
        (Validated::Good(pixels), Some(budget)) if pixels > u128::from(budget.get()) => Validated::fail(TypstError::Budget { path: path.clone(), pixels, budget }),
        (Validated::Good(_), _) => Validated::Good(()),
        (Validated::Fail(errors), _) => Validated::Fail(errors),
    }
}
