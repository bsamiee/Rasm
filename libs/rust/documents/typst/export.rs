use core::alloc::Layout;
use core::mem;
use core::num::NonZero;
use std::io::{self, Write as _};
use std::path::Path;

use cap_std::fs::Dir;
use cap_tempfile::TempFile;
use indexmap::IndexMap;
use jiff::ZonedDateTime;
use jiff::tz::Offset;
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

enum Rendition<'page> {
    Pdf,
    Svg(&'page Page),
    Png(NonZero<usize>, &'page Page, RenderOptions),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn paged<'document>(
    world: &'document dyn DiagnosticWorld,
    document: &'document PagedDocument,
    format: PagedFormat,
    options: &'document BundleOptions,
    raster: &Raster,
    prior: &IndexMap<VirtualPath, u128>,
) -> Validated<Export<impl IndexedParallelIterator<Item = Result<File, TypstError>> + use<'document>>, TypstError> {
    let main = world.main().get().vpath();
    let raster = *raster;
    let pages = numbered_pages(document).filter(|(number, _)| options.pdf.page_ranges.as_ref().is_none_or(|ranges| ranges.includes_page(*number)));
    let mut cache = IndexMap::new();
    let mut changed = Vec::new();
    let mut prepare = |path: VirtualPath, hash, rendition| {
        changed.extend((prior.get(&path) != Some(&hash)).then(|| (path.clone(), rendition)));
        cache.insert(path, hash);
    };
    let budget = match format {
        PagedFormat::Pdf => {
            pages.take(1).for_each(|_| prepare(main.with_extension("pdf"), hash128(&(document, &options.pdf)), Rendition::Pdf));
            Validated::Good(())
        }
        PagedFormat::Svg => {
            let identity = hash128(&options.svg);
            pages.for_each(|(number, page)| prepare(main.with_extension(&format!("{number}.svg")), hash128(&(page, identity)), Rendition::Svg(page)));
            Validated::Good(())
        }
        PagedFormat::Png => {
            let compression = mem::discriminant(&raster.compression);
            within_budget(
                main,
                pages.map(|(number, page)| {
                    let bounds = extent(page, &options.png);
                    let rendering = raster.fit_rendering(bounds, &options.png);
                    let area = pixel_count(main, number, bounds, &rendering);
                    prepare(main.with_extension(&format!("{number}.png")), hash128(&(page, &rendering, compression)), Rendition::Png(number, page, rendering));
                    area
                }),
                raster.budget,
            )
        }
    };
    let files = changed.into_par_iter().map(move |(path, rendition)| {
        let bytes = match rendition {
            Rendition::Pdf => typst_pdf::pdf(document, &options.pdf).map(Bytes::new).map_err(|diagnostics| typst_error(world, &diagnostics)),
            Rendition::Svg(page) => Ok(Bytes::from_string(typst_svg::svg(page, &options.svg))),
            Rendition::Png(number, page, rendering) => raster.encode(page, &rendering).map_err(|source| TypstError::Encode { path: main.clone(), page: number, source }),
        }?;
        Ok(File { path, bytes })
    });
    budget.map(|()| {
        let removed = prior.keys().filter(|&path| !cache.contains_key(path)).cloned().collect();
        Export { cache, removed, files }
    })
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
        .flat_map(|(path, document)| numbered_pages(document).map(move |(number, page)| pixel_count(path, number, extent(page, &options.png), &options.png)));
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
    let now = Offset::UTC.to_datetime(now.timestamp());
    Datetime::from_ymd_hms(i32::from(now.year()), now.month().cast_unsigned(), now.day().cast_unsigned(), now.hour().cast_unsigned(), now.minute().cast_unsigned(), now.second().cast_unsigned())
        .map(Timestamp::new_utc)
}

fn numbered_pages(document: &PagedDocument) -> impl Iterator<Item = (NonZero<usize>, &Page)> {
    document.pages().iter().enumerate().map(|(index, page)| (NonZero::<usize>::MIN.strict_add(index), page))
}

// --- [RASTER] --------------------------------------------------------------------------

impl Raster {
    fn fit_rendering(self, bounds: Size, options: &RenderOptions) -> RenderOptions {
        let density = options.pixel_per_pt.get();
        let fitted = self.fit.map_or(density, |fit| {
            let axes = fit.zip_map(bounds, |pixels, points| f64::from(pixels.get()) / points.to_pt());
            density.min(axes.x).min(axes.y)
        });
        RenderOptions { pixel_per_pt: fitted.into(), ..*options }
    }

    fn encode(self, page: &Page, options: &RenderOptions) -> Result<Bytes, png::EncodingError> {
        let pixmap = typst_render::render(page, options);
        let pixels_per_metre = (options.pixel_per_pt.get() * Abs::cm(100.0).to_pt()).round().to_int_saturating::<u32>();
        let mut data = Vec::new();
        let mut encoder = Encoder::new(&mut data, pixmap.width(), pixmap.height());
        encoder.set_color(ColorType::Rgba);
        encoder.set_source_srgb(SrgbRenderingIntent::RelativeColorimetric);
        encoder.set_pixel_dims(NonZero::new(pixels_per_metre).map(|density| PixelDimensions { xppu: density.get(), yppu: density.get(), unit: Unit::Meter }));
        encoder.set_compression(self.compression);
        let mut writer = encoder.write_header()?;
        writer.write_image_data(&pixmap.take_demultiplied())?;
        writer.finish()?;
        Ok(Bytes::new(data))
    }
}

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
