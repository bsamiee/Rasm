use core::mem;
use core::num::NonZero;
use std::sync::OnceLock;

use ecow::eco_format;
use jiff::ZonedDateTime;
use jiff::tz::Offset;
use png::Compression;
use rayon::iter::{IndexedParallelIterator, IntoParallelRefIterator as _, ParallelIterator as _};
use tiny_skia::Pixmap;
use typst::diag::At as _;
use typst::foundations::{Bytes, Datetime, IntoValue as _, Str};
use typst::model::PagedFormat;
use typst::syntax::{Span, VirtualPath};
use typst::utils::hash128;
use typst_bundle::{Bundle, BundleDocument, BundleFile, BundleOptions, VirtualFs};
use typst_html::{HtmlDocument, HtmlOptions};
use typst_kit::diagnostics::DiagnosticWorld;
use typst_layout::{Page, PagedDocument};
use typst_pdf::{PdfOptions, Timestamp};
use typst_render::RenderOptions;
use typst_svg::SvgOptions;
use validated::Validated;

use crate::diagnostics::typst_error;
use crate::{Document, TypstError};

use self::raster::Raster;

// --- [MODULES] -------------------------------------------------------------------------

pub mod publication;
pub mod raster;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct File {
    pub path: VirtualPath,
    pub bytes: Bytes,
}

#[derive(Debug)]
pub struct Plan<'document> {
    pub mut(self) entries: Box<[Entry<'document>]>,
}

#[derive(Debug)]
pub struct Entry<'document> {
    pub mut(self) path: VirtualPath,
    rendition: Rendition<'document>,
    fingerprint: OnceLock<u128>,
}

#[derive(derive_more::Debug)]
enum Rendition<'document> {
    Pdf {
        #[debug(skip)]
        world: &'document dyn DiagnosticWorld,
        #[debug(skip)]
        document: &'document PagedDocument,
        options: &'document PdfOptions,
    },
    Svg { page: &'document Page, options: &'document SvgOptions },
    Png { number: NonZero<usize>, page: &'document Page, options: RenderOptions, compression: Compression },
    Bytes(&'document Bytes),
}

// --- [PLANS] ---------------------------------------------------------------------------

impl<'document> Plan<'document> {
    fn new(files: impl IntoIterator<Item = (VirtualPath, Rendition<'document>)>) -> Self {
        let entries = files.into_iter().map(|(path, rendition)| Entry { path, rendition, fingerprint: OnceLock::new() }).collect();
        Self { entries }
    }

    pub fn files(&self) -> impl IndexedParallelIterator<Item = Result<File, TypstError>> { self.entries.par_iter().map(Entry::render) }
}

impl<'files> From<&'files VirtualFs> for Plan<'files> {
    fn from(files: &'files VirtualFs) -> Self { Self::new(files.iter().map(|(path, bytes)| (path.clone(), Rendition::Bytes(bytes)))) }
}

impl Entry<'_> {
    pub fn render(&self) -> Result<File, TypstError> {
        let bytes = match &self.rendition {
            Rendition::Pdf { world, document, options } => pdf(*world, document, options)?,
            Rendition::Svg { page, options } => Bytes::from_string(typst_svg::svg(page, options)),
            Rendition::Png { number, page, options, compression } => raster::encode(page, options, *compression)
                .map_err(|source| TypstError::Encode { path: self.path.clone(), page: *number, source })?,
            Rendition::Bytes(bytes) => (*bytes).clone(),
        };
        Ok(File { path: self.path.clone(), bytes })
    }

    #[must_use]
    pub fn fingerprint(&self) -> u128 {
        *self.fingerprint.get_or_init(|| {
            let kind = mem::discriminant(&self.rendition);
            match &self.rendition {
                Rendition::Pdf { document, options, .. } => hash128(&(kind, document, options)),
                Rendition::Svg { page, options } => hash128(&(kind, page, options)),
                Rendition::Png { page, options, compression, .. } => hash128(&(kind, page, options, mem::discriminant(compression))),
                Rendition::Bytes(bytes) => hash128(&(kind, bytes)),
            }
        })
    }
}

// --- [FORMATS] -------------------------------------------------------------------------

impl Document<PagedDocument> {
    pub fn pdf(&self, options: &PdfOptions) -> Result<Bytes, TypstError> { pdf(&self.world, &self.output, options) }

    #[must_use]
    pub fn export<'document>(&'document self, format: PagedFormat, options: &'document BundleOptions, raster: Raster) -> Validated<Plan<'document>, TypstError> {
        paged(&self.world, &self.output, format, options, raster)
    }

    pub fn preview(&self, number: NonZero<usize>, options: &RenderOptions, raster: Raster) -> Result<Pixmap, TypstError> {
        let path = self.world.main.get().vpath();
        let page = page(path, &self.output, number)?;
        let (rendering, pixels) = raster.prepare(path, number, page, options)?;
        raster::limit(path, pixels, raster.budget)?;
        Ok(typst_render::render(page, &rendering))
    }
}

impl Document<HtmlDocument> {
    pub fn html(&self, options: &HtmlOptions) -> Result<Bytes, TypstError> { html(&self.world, &self.output, options) }
}

impl Document<Bundle> {
    #[must_use]
    pub fn bundle(&self, options: &BundleOptions, budget: Option<NonZero<u64>>) -> Validated<VirtualFs, TypstError> { bundle(&self.world, &self.output, options, budget) }
}

#[must_use]
pub fn paged<'document>(
    world: &'document dyn DiagnosticWorld, document: &'document PagedDocument, format: PagedFormat, options: &'document BundleOptions, raster: Raster,
) -> Validated<Plan<'document>, TypstError> {
    let main = world.main().get().vpath();
    format.into_value().cast::<Str>().at(Span::detached()).map_or_else(
        |diagnostics| Validated::fail(typst_error(world, &diagnostics)),
        |extension| {
            let pages = document
                .pages()
                .iter()
                .enumerate()
                .filter(|(index, _)| options.pdf.page_ranges.as_ref().is_none_or(|ranges| ranges.includes_page_index(*index)))
                .map(|(index, page)| (NonZero::<usize>::MIN.strict_add(index), page));
            let numbered = |(number, page)| (main.with_extension(&eco_format!("{number}.{extension}")), number, page);
            match format {
                PagedFormat::Pdf => Validated::Good(Plan::new(
                    pages.take(1).map(|_| (main.with_extension(&extension), Rendition::Pdf { world, document, options: &options.pdf })),
                )),
                PagedFormat::Svg => Validated::Good(Plan::new(
                    pages.map(numbered).map(|(path, _, page)| (path, Rendition::Svg { page, options: &options.svg })),
                )),
                PagedFormat::Png => png_plan(main, pages.map(numbered), &options.png, raster),
            }
        },
    )
}

fn png_plan<'document>(
    main: &VirtualPath, pages: impl Iterator<Item = (VirtualPath, NonZero<usize>, &'document Page)>, options: &RenderOptions, raster: Raster,
) -> Validated<Plan<'document>, TypstError> {
    let prepared = pages
        .map(|(path, number, page)| {
            let (options, pixels) = raster.prepare(main, number, page, options)?;
            Ok(((path, Rendition::Png { number, page, options, compression: raster.compression }), pixels))
        })
        .collect::<Validated<Vec<_>, _>>();
    match prepared {
        Validated::Good(prepared) => raster::limit(main, prepared.iter().map(|(_, pixels)| *pixels).sum(), raster.budget)
            .map(|()| Plan::new(prepared.into_iter().map(|(file, _)| file)))
            .into(),
        Validated::Fail(errors) => Validated::Fail(errors),
    }
}

fn pdf(world: &dyn DiagnosticWorld, document: &PagedDocument, options: &PdfOptions) -> Result<Bytes, TypstError> {
    typst_pdf::pdf(document, options).map(Bytes::new).map_err(|diagnostics| typst_error(world, &diagnostics))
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
            BundleFile::Document(BundleDocument::Paged(document, extras)) => match extras.format {
                PagedFormat::Pdf => None,
                PagedFormat::Png => Some((path, document, Some(&options.png))),
                PagedFormat::Svg => Some((path, document, None)),
            },
            _ => None,
        })
        .map(|(path, document, rendering)| {
            let first = NonZero::<usize>::MIN;
            let page = page(path, document, first)?;
            rendering.map_or(Ok(0), |options| raster::pixels(path, first, page, options))
        })
        .sum::<Validated<u128, _>>();
    match pixels {
        Validated::Good(pixels) => raster::limit(world.main().get().vpath(), pixels, budget)
            .and_then(|()| typst_bundle::export(bundle, options).map_err(|diagnostics| typst_error(world, &diagnostics)))
            .into(),
        Validated::Fail(errors) => Validated::Fail(errors),
    }
}

#[must_use]
pub fn timestamp(now: &ZonedDateTime) -> Option<Timestamp> {
    let now = Offset::UTC.to_datetime(now.timestamp());
    Datetime::from_ymd_hms(i32::from(now.year()), now.month().cast_unsigned(), now.day().cast_unsigned(), now.hour().cast_unsigned(), now.minute().cast_unsigned(), now.second().cast_unsigned())
        .map(Timestamp::new_utc)
}

fn page<'document>(path: &VirtualPath, document: &'document PagedDocument, number: NonZero<usize>) -> Result<&'document Page, TypstError> {
    let pages = document.pages();
    pages.get(number.get() - 1).ok_or_else(|| TypstError::Page { path: path.clone(), page: number, count: pages.len() })
}
