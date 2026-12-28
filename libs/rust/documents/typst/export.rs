use core::mem;
use core::num::NonZero;
use std::sync::OnceLock;

use ecow::eco_format;
use indexmap::IndexMap;
use jiff::ZonedDateTime;
use jiff::tz::Offset;
use png::Compression;
use rayon::iter::{IndexedParallelIterator, IntoParallelRefIterator as _, ParallelIterator as _};
use rustc_hash::FxBuildHasher;
use typst::foundations::{Bytes, Datetime, IntoValue as _, Value};
use typst::layout::PageRanges;
use typst::model::PagedFormat;
use typst::syntax::VirtualPath;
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

pub mod imposition;
pub mod publication;
pub mod raster;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct File {
    pub path: VirtualPath,
    pub bytes: Bytes,
}

#[derive(derive_more::Debug)]
pub enum Output<'document> {
    Pdf {
        path: VirtualPath,
        #[debug(skip)]
        document: (Option<&'document dyn DiagnosticWorld>, &'document PagedDocument),
        options: &'document PdfOptions,
    },
    Html {
        path: VirtualPath,
        #[debug(skip)]
        document: (Option<&'document dyn DiagnosticWorld>, &'document HtmlDocument),
        options: &'document HtmlOptions,
    },
    Svg {
        stem: VirtualPath,
        document: &'document PagedDocument,
        ranges: Option<&'document PageRanges>,
        options: &'document SvgOptions,
    },
    Png {
        stem: VirtualPath,
        document: &'document PagedDocument,
        ranges: Option<&'document PageRanges>,
        options: &'document RenderOptions,
        raster: Raster,
    },
    Files(&'document VirtualFs),
}

#[derive(Debug)]
pub struct Plan<'document> {
    entries: IndexMap<VirtualPath, (Rendition<'document>, OnceLock<u128>), FxBuildHasher>,
}

#[derive(Debug, Clone, Copy)]
pub struct Entry<'plan> {
    pub mut(self) path: &'plan VirtualPath,
    rendition: &'plan Rendition<'plan>,
    fingerprint: &'plan OnceLock<u128>,
}

#[derive(derive_more::Debug)]
enum Rendition<'document> {
    Pdf {
        #[debug(skip)]
        document: (Option<&'document dyn DiagnosticWorld>, &'document PagedDocument),
        options: &'document PdfOptions,
    },
    Html {
        #[debug(skip)]
        document: (Option<&'document dyn DiagnosticWorld>, &'document HtmlDocument),
        options: &'document HtmlOptions,
        bytes: OnceLock<Bytes>,
    },
    Svg { page: &'document Page, options: &'document SvgOptions },
    Png { number: NonZero<usize>, page: &'document Page, options: RenderOptions, compression: Compression },
    Bytes(&'document Bytes),
}

// --- [PLANNING] ------------------------------------------------------------------------

impl<'document, T> From<&'document Document<T>> for (Option<&'document dyn DiagnosticWorld>, &'document T) {
    fn from(document: &'document Document<T>) -> Self { (Some(&document.world), &document.output) }
}

impl<'document> Plan<'document> {
    #[must_use]
    pub fn new(outputs: impl IntoIterator<Item = Output<'document>>) -> Validated<Self, TypstError> {
        outputs.into_iter().map(Output::prepare).collect::<Validated<Vec<_>, _>>().map(|groups| Self::from_renditions(groups.into_iter().flatten()))
    }

    fn from_renditions(files: impl IntoIterator<Item = (VirtualPath, Rendition<'document>)>) -> Self {
        Self { entries: files.into_iter().map(|(path, rendition)| (path, (rendition, OnceLock::new()))).collect() }
    }

    pub fn entries(&self) -> impl IndexedParallelIterator<Item = Entry<'_>> { self.entries.par_iter().map(Entry::new) }

    #[must_use]
    pub fn get(&self, path: &VirtualPath) -> Option<Entry<'_>> { self.entries.get_key_value(path).map(Entry::new) }

    pub fn files(&self) -> impl IndexedParallelIterator<Item = Result<File, TypstError>> { self.entries().map(Entry::render) }
}

impl<'document> From<&'document VirtualFs> for Plan<'document> {
    fn from(files: &'document VirtualFs) -> Self { Self::from_renditions(existing(files)) }
}

impl<'document> Output<'document> {
    fn prepare(self) -> Validated<Vec<(VirtualPath, Rendition<'document>)>, TypstError> {
        match self {
            Self::Pdf { path, document, options } => Validated::Good(selected(document.1, options.page_ranges.as_ref())
                .next().map(|_| (path, Rendition::Pdf { document, options })).into_iter().collect()),
            Self::Html { path, document, options } => Validated::Good(vec![(path, Rendition::Html { document, options, bytes: OnceLock::new() })]),
            Self::Svg { stem, document, ranges, options } => Validated::Good(
                selected(document, ranges).map(numbered(&stem, PagedFormat::Svg))
                    .map(|(path, _, page)| (path, Rendition::Svg { page, options })).collect(),
            ),
            Self::Png { stem, document, ranges, options, raster } => {
                let prepared = selected(document, ranges).map(numbered(&stem, PagedFormat::Png))
                    .map(|(path, number, page)| {
                        let (options, pixels) = raster.prepare(&stem, number, page, options)?;
                        Ok(((path, Rendition::Png { number, page, options, compression: raster.compression }), pixels))
                    })
                    .collect::<Validated<Vec<_>, _>>();
                match prepared {
                    Validated::Good(prepared) => raster::limit(&stem, prepared.iter().map(|(_, pixels)| *pixels).sum(), raster.budget)
                        .map(|()| prepared.into_iter().map(|(file, _)| file).collect())
                        .into(),
                    Validated::Fail(errors) => Validated::Fail(errors),
                }
            }
            Self::Files(files) => Validated::Good(existing(files).collect()),
        }
    }
}

fn existing(files: &VirtualFs) -> impl Iterator<Item = (VirtualPath, Rendition<'_>)> {
    files.iter().map(|(path, bytes)| (path.clone(), Rendition::Bytes(bytes)))
}

fn selected<'document>(document: &'document PagedDocument, ranges: Option<&PageRanges>) -> impl Iterator<Item = (NonZero<usize>, &'document Page)> {
    document.pages().iter().enumerate()
        .filter(move |(index, _)| ranges.is_none_or(|ranges| ranges.includes_page_index(*index)))
        .map(|(index, page)| (NonZero::<usize>::MIN.strict_add(index), page))
}

fn numbered<'document>(stem: &VirtualPath, format: PagedFormat) -> impl FnMut((NonZero<usize>, &'document Page)) -> (VirtualPath, NonZero<usize>, &'document Page) {
    let Value::Str(extension) = format.into_value() else { unreachable!() };
    move |(number, page)| {
        let suffix = eco_format!("{number}.{extension}");
        let path = match stem.is_root() {
            true => stem.join(&suffix).expect("a page number and its format form a file name"),
            false => stem.with_extension(&suffix),
        };
        (path, number, page)
    }
}

// --- [ENCODING] ------------------------------------------------------------------------

impl<'plan> Entry<'plan> {
    fn new((path, (rendition, fingerprint)): (&'plan VirtualPath, &'plan (Rendition<'_>, OnceLock<u128>))) -> Self {
        Self { path, rendition, fingerprint }
    }

    pub fn render(self) -> Result<File, TypstError> { Ok(File { path: self.path.clone(), bytes: self.bytes()? }) }

    pub fn fingerprint(self) -> Result<u128, TypstError> {
        self.fingerprint.get_or_try_init(|| {
            let kind = mem::discriminant(self.rendition);
            Ok(match self.rendition {
                Rendition::Pdf { document: (_, document), options } => hash128(&(kind, document, options)),
                Rendition::Html { .. } => hash128(&(kind, self.bytes()?)),
                Rendition::Svg { page, options } => hash128(&(kind, page, options)),
                Rendition::Png { page, options, compression, .. } => hash128(&(kind, page, options, mem::discriminant(compression))),
                Rendition::Bytes(bytes) => hash128(&(kind, bytes)),
            })
        }).copied()
    }

    fn bytes(self) -> Result<Bytes, TypstError> {
        match self.rendition {
            Rendition::Pdf { document: (world, document), options } => pdf(*world, document, options),
            Rendition::Html { document: (world, document), options, bytes } => bytes.get_or_try_init(|| html(*world, document, options)).cloned(),
            Rendition::Svg { page, options } => Ok(Bytes::from_string(typst_svg::svg(page, options))),
            Rendition::Png { number, page, options, compression } => raster::encode(page, options, *compression)
                .map_err(|source| TypstError::Encode { path: self.path.clone(), page: *number, source }),
            Rendition::Bytes(bytes) => Ok((*bytes).clone()),
        }
    }
}

impl Document<PagedDocument> {
    pub fn pdf(&self, options: &PdfOptions) -> Result<Bytes, TypstError> { pdf(Some(&self.world), &self.output, options) }
}

impl Document<HtmlDocument> {
    pub fn html(&self, options: &HtmlOptions) -> Result<Bytes, TypstError> { html(Some(&self.world), &self.output, options) }
}

impl Document<Bundle> {
    #[must_use]
    pub fn bundle(&self, options: &BundleOptions, budget: Option<NonZero<u64>>) -> Validated<VirtualFs, TypstError> { bundle(&self.world, &self.output, options, budget) }
}

fn pdf(world: Option<&dyn DiagnosticWorld>, document: &PagedDocument, options: &PdfOptions) -> Result<Bytes, TypstError> {
    typst_pdf::pdf(document, options).map(Bytes::new).map_err(|diagnostics| typst_error(world, &diagnostics))
}

fn html(world: Option<&dyn DiagnosticWorld>, document: &HtmlDocument, options: &HtmlOptions) -> Result<Bytes, TypstError> {
    typst_html::html(document, options).map(Bytes::from_string).map_err(|diagnostics| typst_error(world, &diagnostics))
}

#[must_use]
pub fn bundle(world: &dyn DiagnosticWorld, bundle: &Bundle, options: &BundleOptions, budget: Option<NonZero<u64>>) -> Validated<VirtualFs, TypstError> {
    let pixels = bundle
        .files.iter()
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
            .and_then(|()| typst_bundle::export(bundle, options).map_err(|diagnostics| typst_error(Some(world), &diagnostics)))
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
