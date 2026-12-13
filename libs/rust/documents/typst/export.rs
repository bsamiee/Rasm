use core::mem;
use core::num::NonZero;
use std::io;
use std::path::Path;

use cap_std::fs::Dir;
use indexmap::IndexMap;
use jiff::ZonedDateTime;
use jiff::tz::TimeZone;
use png::{ColorType, Compression, Encoder, PixelDimensions, SrgbRenderingIntent, Unit};
use rayon::iter::{IndexedParallelIterator, IntoParallelIterator, IntoParallelRefIterator as _, ParallelIterator as _};
use typst::foundations::{Bytes, Datetime};
use typst::layout::{Abs, Axes, Size};
use typst::model::PagedFormat;
use typst::syntax::VirtualPath;
use typst::utils::hash128;
use typst_bundle::{Bundle, BundleDocument, BundleFile, BundleOptions, PagedExtras, VirtualFs};
use typst_html::{HtmlDocument, HtmlOptions};
use typst_kit::diagnostics::DiagnosticWorld;
use typst_layout::{Page, PagedDocument};
use typst_pdf::Timestamp;
use typst_render::RenderOptions;
use validated::Validated;

use crate::{TypesetError, typst_error};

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

// --- [EXPORTS]

#[must_use]
pub fn paged(
    world: &dyn DiagnosticWorld,
    document: &PagedDocument,
    format: PagedFormat,
    options: &BundleOptions,
    raster: &Raster,
    prior: &IndexMap<VirtualPath, u128>,
) -> Validated<Export<impl IndexedParallelIterator<Item = Result<File, TypesetError>>>, TypesetError> {
    let main = world.main().get().vpath();
    let scaled = move |page: &Page| {
        let extent = extent(page, &options.png);
        let pixel_per_pt = options.png.pixel_per_pt.get();
        let pixel_per_pt = raster.fit.map_or(pixel_per_pt, |fit| pixel_per_pt.min(f64::from(fit.x.get()) / extent.x.to_pt()).min(f64::from(fit.y.get()) / extent.y.to_pt()));
        RenderOptions { pixel_per_pt: pixel_per_pt.into(), ..options.png.clone() }
    };
    let selected = document
        .pages()
        .par_iter()
        .enumerate()
        .map(|(index, page)| (NonZero::<usize>::MIN.strict_add(index), page))
        .filter(|(number, _)| options.pdf.page_ranges.as_ref().is_none_or(|ranges| ranges.includes_page(*number)))
        .collect::<Vec<_>>();
    let numbered: fn(&VirtualPath, &str, NonZero<usize>) -> VirtualPath = |main, extension, number| main.with_extension(&format!("{number}.{extension}"));
    let (extension, identity, limit, named): (&str, u128, usize, fn(&VirtualPath, &str, NonZero<usize>) -> VirtualPath) = match format {
        PagedFormat::Pdf => ("pdf", hash128(&(document, &options.pdf)), 1, |main, extension, _| main.with_extension(extension)),
        PagedFormat::Png => ("png", hash128(&mem::discriminant(&raster.compression)), selected.len(), numbered),
        PagedFormat::Svg => ("svg", hash128(&options.svg), selected.len(), numbered),
    };
    match format {
        PagedFormat::Png => within_budget(main, selected.iter().map(|&(number, page)| pixel_count(main, number, page, &scaled(page))), raster.budget),
        PagedFormat::Pdf | PagedFormat::Svg => Validated::Good(()),
    }
    .ok()
    .map_or_else(Validated::Fail, |()| {
        let entries = selected
            .into_par_iter()
            .take(limit)
            .map(|(number, page)| {
                let path = named(main, extension, number);
                let hash = match format {
                    PagedFormat::Pdf => identity,
                    PagedFormat::Svg => hash128(&(page, identity)),
                    PagedFormat::Png => hash128(&(page, scaled(page), identity)),
                };
                (path, hash, number, page)
            })
            .collect::<Vec<_>>();
        let changed = entries.iter().filter(|(path, hash, ..)| prior.get(path) != Some(hash)).map(|(path, _, number, page)| (path.clone(), *number, *page)).collect::<Vec<_>>();
        let hashes = entries.into_iter().map(|(path, hash, ..)| (path, hash)).collect::<IndexMap<_, _>>();
        let removed = prior.keys().filter(|path| !hashes.contains_key(*path)).cloned().collect();
        Validated::Good(Export {
            cache: hashes,
            removed,
            files: changed.into_par_iter().map(move |(path, number, page)| {
                match format {
                    PagedFormat::Pdf => typst_pdf::pdf(document, &options.pdf).map(Bytes::new).map_err(|diagnostics| typst_error(world, &diagnostics)),
                    PagedFormat::Svg => Ok(Bytes::from_string(typst_svg::svg(page, &options.svg))),
                    PagedFormat::Png => {
                        let rendering = scaled(page);
                        let pixmap = typst_render::render(page, &rendering);
                        let density = NonZero::new((rendering.pixel_per_pt.get() * Abs::cm(100.0).to_pt()).round().to_int_saturating::<u32>()).map(|ppu| PixelDimensions {
                            xppu: ppu.get(),
                            yppu: ppu.get(),
                            unit: Unit::Meter,
                        });
                        let mut data = Vec::new();
                        let mut encoder = Encoder::new(&mut data, pixmap.width(), pixmap.height());
                        encoder.set_color(ColorType::Rgba);
                        encoder.set_source_srgb(SrgbRenderingIntent::RelativeColorimetric);
                        encoder.set_pixel_dims(density);
                        encoder.set_compression(raster.compression);
                        encoder
                            .write_header()
                            .and_then(|mut writer| writer.write_image_data(&pixmap.take_demultiplied()).and_then(|()| writer.finish()))
                            .map(|()| Bytes::new(data))
                            .map_err(|source| TypesetError::Encode { path: main.clone(), page: number, source })
                    }
                }
                .map(|bytes| File { path, bytes })
            }),
        })
    })
}

pub fn html(world: &dyn DiagnosticWorld, document: &HtmlDocument, options: &HtmlOptions) -> Result<Bytes, TypesetError> {
    typst_html::html(document, options).map(Bytes::from_string).map_err(|diagnostics| typst_error(world, &diagnostics))
}

#[must_use]
pub fn bundle(world: &dyn DiagnosticWorld, bundle: &Bundle, options: &BundleOptions, budget: Option<NonZero<u64>>) -> Validated<VirtualFs, TypesetError> {
    let pixels = bundle
        .files
        .iter()
        .filter_map(|(path, file)| match file {
            BundleFile::Document(BundleDocument::Paged(document, PagedExtras { format: PagedFormat::Png, .. })) => Some((path, document)),
            BundleFile::Document(BundleDocument::Paged(_, PagedExtras { format: PagedFormat::Pdf | PagedFormat::Svg, .. }) | BundleDocument::Html(_)) | BundleFile::Asset(_) => None,
        })
        .flat_map(|(path, document)| document.pages().iter().enumerate().map(move |(index, page)| pixel_count(path, NonZero::<usize>::MIN.strict_add(index), page, &options.png)));
    within_budget(world.main().get().vpath(), pixels, budget)
        .ok()
        .map_or_else(Validated::Fail, |()| typst_bundle::export(bundle, options).map_err(|diagnostics| typst_error(world, &diagnostics)).into())
}

#[must_use]
pub fn write<I>(directory: &Dir, files: I) -> Validated<(), TypesetError>
where I: IntoParallelIterator<Item = Result<File, TypesetError>> {
    let written = |path: &VirtualPath, bytes: &Bytes| -> io::Result<()> {
        let target = Path::new(path.get_without_slash());
        target.parent().map(|parent| directory.create_dir_all(parent)).transpose()?;
        directory.write(target, bytes)
    };
    files
        .into_par_iter()
        .map(|file| {
            let File { path, bytes } = file?;
            written(&path, &bytes).map_err(|source| TypesetError::Write { path, source })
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
    let bleed = options.render_bleed.then_some(page.bleed).unwrap_or_default();
    page.frame.size() + bleed.sum_by_axis()
}

fn pixel_count(path: &VirtualPath, number: NonZero<usize>, page: &Page, options: &RenderOptions) -> Result<u64, TypesetError> {
    let size = extent(page, options).map(|axis| (options.pixel_per_pt.get().cast::<f32>() * axis.to_pt().cast::<f32>()).round().max(1.0).to_int_saturating::<u32>());
    let row_fits = size.x <= i32::MAX.cast_unsigned() / 4;
    row_fits.then(|| u64::from(size.x) * u64::from(size.y)).ok_or_else(|| TypesetError::Raster { path: path.clone(), page: number, width: size.x, height: size.y })
}

fn within_budget<I>(path: &VirtualPath, pixels: I, budget: Option<NonZero<u64>>) -> Validated<(), TypesetError>
where I: IntoIterator<Item = Result<u64, TypesetError>> {
    match (pixels.into_iter().map(|count| count.map(u128::from)).sum::<Validated<u128, _>>(), budget) {
        (Validated::Good(pixels), Some(budget)) if pixels > u128::from(budget.get()) => Validated::fail(TypesetError::Budget { path: path.clone(), pixels, budget }),
        (Validated::Good(_), _) => Validated::Good(()),
        (Validated::Fail(errors), _) => Validated::Fail(errors),
    }
}
