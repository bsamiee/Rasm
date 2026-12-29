use core::num::NonZero;
use core::{iter, ptr};

use hayro_syntax::page::Page;
use image::RgbaImage;
use itertools::Itertools as _;
use kurbo::{Affine, Point, Rect};
use pixel_diff::{DiffOptions, DiffResult, PixelError, PixelRect, RgbaView};

use super::overlay::Registration;
use super::{MAX_TILE, Raster, Renderer, Window, shift, visible};
use crate::extraction::text::corners;
use crate::{Document, PdfError};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PAGE_REGIONS]

#[derive(Debug, Clone, Copy)]
pub struct Comparison<'area> {
    pub registration: Registration,
    pub ignored: &'area [Rect] = &[],
}

#[derive(Debug, Clone)]
pub struct Difference {
    pub registration: Registration,
    pub page_bounds: [Rect; 2],
    pub pixel_offset: [u32; 2],
    pub pixels_to_comparison: Affine,
    pub pixels: DiffResult,
}

impl Difference {
    pub fn regions(&self) -> impl Iterator<Item = Rect> { self.pixels.clusters.iter().map(|&region| self.pixels_to_comparison.transform_rect_bbox(points(region))) }

    pub fn page_regions(&self) -> impl Iterator<Item = [[Point; 4]; 2]> {
        let to_pages = self.registration.transforms.map(|transform| transform.inverse() * self.pixels_to_comparison);
        self.pixels.clusters.iter().map(move |&region| {
            let corners = corners(points(region));
            to_pages.map(|to_page| corners.map(|corner| to_page * corner))
        })
    }
}

// --- [PIXEL_COMPARISON]

struct Pair<'document> {
    registration: Registration,
    pages: [(&'document Page<'document>, Affine, Rect); 2],
    window: Window,
    ignored: Vec<PixelRect>,
    same: bool,
}

impl<'document> Pair<'document> {
    fn new(documents: [&'document Document; 2], Comparison { registration, ignored }: Comparison<'_>, density: f64) -> Result<Self, PdfError> {
        let pages @ [(before, initial, initial_bounds), (after, revised, revised_bounds)] = registration.pages(documents)?;
        let window = Window::new(registration.window([initial_bounds, revised_bounds])?, density)?;
        (!window.extent.contains(&0)).ok_or(PixelError::EmptyImage)?;
        let to_pixels = Affine::scale(density).then_translate(-window.origin.to_vec2());
        let bounds = points(PixelRect::new(0, 0, window.extent[0], window.extent[1]));
        let ignored = ignored
            .iter()
            .map(|&region| {
                region.is_finite().ok_or(PdfError::Area(region))?;
                let region = visible(bounds, Some(to_pixels.transform_rect_bbox(region)))?;
                Ok((!region.is_zero_area()).then(|| {
                    let rect = region.expand();
                    let [x, y, width, height] = [rect.x0, rect.y0, rect.width(), rect.height()].map(f64::to_int_saturating::<u32>);
                    PixelRect::new(x, y, width, height)
                }))
            })
            .filter_map(Result::transpose)
            .collect::<Result<_, PdfError>>()?;
        Ok(Self { registration, pages, window, ignored, same: ptr::eq(before, after) && initial == revised })
    }
}

struct Comparator<'document, 'options> {
    before: Renderer<'document>,
    after: Option<Renderer<'document>>,
    images: [RgbaImage; 2],
    masks: &'options [PixelRect],
    similarity: bool,
    local: DiffOptions,
    radius: u32,
}

impl<'document, 'options> Comparator<'document, 'options> {
    fn new([before, after]: [&'document Document; 2], raster: &Raster, options: &'options DiffOptions, tile: Option<u16>, radius: u16) -> Result<Self, PdfError> {
        let render = |document| {
            Renderer::new(document, raster).map(|mut renderer| {
                renderer.tile = tile.and_then(|edge| NonZero::new(edge + 2 * radius)).unwrap_or(renderer.tile);
                renderer
            })
        };
        Ok(Self {
            before: render(before)?,
            after: (!ptr::eq(before.as_ref(), after.as_ref())).then(|| render(after)).transpose()?,
            images: [RgbaImage::default(), RgbaImage::default()],
            masks: &options.ignore_regions,
            similarity: options.compute_ssim,
            local: DiffOptions { compute_ssim: false, ..options.clone() },
            radius: radius.into(),
        })
    }

    fn compare(&mut self, pair: &Pair<'document>, core: PixelRect) -> Result<Difference, PdfError> {
        let buffered = surrounding(core, pair.window.extent, self.radius);
        let interior = PixelRect::new(core.x - buffered.x, core.y - buffered.y, core.width, core.height);
        let window = Window { origin: pair.window.origin + shift([buffered.x, buffered.y]), extent: [buffered.width, buffered.height], ..pair.window };
        let [(before, initial, initial_bounds), (after, revised, revised_bounds)] = pair.pages;
        let [first, second] = &mut self.images;
        self.before.paint(before, initial, window, first)?;
        (!pair.same).then(|| self.after.as_mut().unwrap_or(&mut self.before).paint(after, revised, window, second)).transpose()?;
        let masks = |bounds| iter::chain(self.masks, &pair.ignored).filter_map(move |&region| clipped(region, bounds));

        self.local.ignore_regions.clear();
        self.local.ignore_regions.extend(masks(buffered));
        let [x, y, width, height] = [interior.x, interior.y, interior.width, interior.height];
        self.local.ignore_regions.extend(
            [
                PixelRect::new(0, 0, buffered.width, y),
                PixelRect::new(0, y + height, buffered.width, buffered.height - y - height),
                PixelRect::new(0, y, x, height),
                PixelRect::new(x + width, y, buffered.width - x - width, height),
            ]
            .into_iter()
            .filter(|region| region.width != 0 && region.height != 0),
        );

        let other = (!pair.same).then_some(&mut *second);
        let mut pixels = pixel_diff::diff(view(first), view(other.as_deref().unwrap_or(first)), &self.local)?;
        let total_pixels = u64::from(width) * u64::from(height);
        let ignored_pixels = pixels.ignored_pixels - (pixels.total_pixels - total_pixels);
        let diff_image = pixels.diff_image.map(|mut image| {
            let len = crop(&mut image.data, buffered.width, interior).len();
            image.data.truncate(len);
            pixel_diff::RgbaImage { width, height, data: image.data }
        });
        pixels.clusters.iter_mut().for_each(|region| {
            region.x -= x;
            region.y -= y;
        });
        let ssim = self
            .similarity
            .then(|| {
                self.local.ignore_regions.clear();
                self.local.ignore_regions.extend(masks(core));
                let first = RgbaView { width, height, data: crop(first, buffered.width, interior) };
                let compared = other.map_or(first, |image| RgbaView { width, height, data: crop(image, buffered.width, interior) });
                pixel_diff::ssim_ignoring(first, compared, &self.local.ignore_regions)
            })
            .transpose()?
            .flatten();
        Ok(Difference {
            registration: pair.registration,
            page_bounds: [initial_bounds, revised_bounds],
            pixel_offset: [core.x, core.y],
            pixels_to_comparison: pair.window.pixels_to_page().pre_translate(shift([core.x, core.y])),
            pixels: DiffResult { width, height, total_pixels, ignored_pixels, diff_image, ssim, ..pixels },
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PAGE_PAIRS]

pub fn differences<'document, 'area, 'options, I>(
    documents: [&'document Document; 2],
    comparisons: I,
    raster: &Raster,
    options: &'options DiffOptions,
) -> Result<impl Iterator<Item = Result<Difference, PdfError>> + use<'document, 'area, 'options, I>, PdfError>
where
    I: IntoIterator<Item = Comparison<'area>>,
{
    let mut comparator = Comparator::new(documents, raster, options, None, 0)?;
    Ok(comparisons.into_iter().map(move |request| {
        let pair = Pair::new(documents, request, comparator.before.density)?;
        let [width, height] = pair.window.extent;
        comparator.compare(&pair, PixelRect::new(0, 0, width, height))
    }))
}

pub fn difference_tiles<'document, 'area, 'options, I>(
    documents: [&'document Document; 2],
    comparisons: I,
    raster: &Raster,
    options: &'options DiffOptions,
) -> Result<impl Iterator<Item = Result<(usize, Difference), PdfError>> + use<'document, 'area, 'options, I>, PdfError>
where
    I: IntoIterator<Item = Comparison<'area>>,
{
    compare(documents, comparisons.into_iter().enumerate(), raster, options)
}

pub(super) fn compare<'document, 'area, 'options, I>(
    documents: [&'document Document; 2],
    comparisons: I,
    raster: &Raster,
    options: &'options DiffOptions,
) -> Result<impl Iterator<Item = Result<(usize, Difference), PdfError>> + use<'document, 'area, 'options, I>, PdfError>
where
    I: Iterator<Item = (usize, Comparison<'area>)>,
{
    let radius = u16::from(!options.include_aa) * 2;
    let tile = raster.tile.get().min(MAX_TILE.get() - 2 * radius);
    let mut comparator = Comparator::new(documents, raster, options, Some(tile), radius)?;
    let density = comparator.before.density;
    let mut render = move |index, pair: &Pair<'document>, region| comparator.compare(pair, region).map(|difference| (index, difference));
    let axis = move |extent: u32| (0..extent).step_by(usize::from(tile)).map(move |start| (start, u32::from(tile).min(extent - start)));
    Ok(gen move {
        for (index, request) in comparisons {
            let pair = match Pair::new(documents, request, density) {
                Ok(pair) => pair,
                Err(error) => {
                    yield Err(error);
                    continue;
                }
            };
            let [columns, rows] = pair.window.extent.map(axis);
            for ((y, height), (x, width)) in rows.cartesian_product(columns) {
                yield render(index, &pair, PixelRect::new(x, y, width, height));
            }
        }
    })
}

// --- [TILE_GEOMETRY]

fn surrounding(PixelRect { x, y, width, height }: PixelRect, [columns, rows]: [u32; 2], radius: u32) -> PixelRect {
    let axis = |start: u32, span: u32, end: u32| {
        let offset = start.saturating_sub(radius);
        (offset, (start + span).saturating_add(radius).min(end) - offset)
    };
    let (x, width) = axis(x, width, columns);
    let (y, height) = axis(y, height, rows);
    PixelRect::new(x, y, width, height)
}

fn clipped(region: PixelRect, window: PixelRect) -> Option<PixelRect> {
    let x = region.x.max(window.x);
    let y = region.y.max(window.y);
    let right = region.x.saturating_add(region.width).min(window.x + window.width);
    let bottom = region.y.saturating_add(region.height).min(window.y + window.height);
    (x < right && y < bottom).then(|| PixelRect::new(x - window.x, y - window.y, right - x, bottom - y))
}

fn points(PixelRect { x, y, width, height }: PixelRect) -> Rect {
    let [x, y, width, height] = [x, y, width, height].map(f64::from);
    Rect::new(x, y, x + width, y + height)
}

// --- [IMAGE_BUFFERS]

fn view(image: &RgbaImage) -> RgbaView<'_> { RgbaView { width: image.width(), height: image.height(), data: image.as_raw() } }

fn crop(data: &mut [u8], source_width: u32, PixelRect { x, y, width, height }: PixelRect) -> &mut [u8] {
    let bytes = |columns: u32| columns as usize * usize::from(<image::Rgba<u8> as image::Pixel>::CHANNEL_COUNT);
    let [source_pitch, width, x] = [source_width, width, x].map(bytes);
    let start = y as usize * source_pitch + x;
    let length = height as usize * width;
    (start != 0 || source_pitch != width).then(|| {
        (0..height as usize).for_each(|row| {
            let from = start + row * source_pitch;
            data.copy_within(from..from + width, row * width);
        });
    });
    &mut data[..length]
}
