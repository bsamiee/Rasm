use core::num::NonZero;
use core::{iter, mem, ptr};

use derive_where::derive_where;
use hayro::vello_cpu::{PixmapMut, RasterizerSettings, RenderContext, Resources, TargetInit};
use hayro::{RenderCache, RenderSettings, render_into};
use hayro_interpret::InterpreterSettings;
use hayro_syntax::page::Page;
use image::{ImageError, Pixel, Rgba, RgbaImage};
use kurbo::{Affine, Point, Rect, Size, Vec2};
use rasm_drawing::Resolution;
use vello_common::pixmap::unpremultiply_rgba8;
use vello_common::tile::Tile;

use self::appearance::Pipeline;
use crate::document::{frame, per_point};
use crate::{Document, PdfError};

// --- [MODULES] -------------------------------------------------------------------------

mod appearance;
mod comparison;
pub mod overlay;
pub mod review;
mod svg;
pub mod text;

// --- [VALUES] --------------------------------------------------------------------------

const MAX_TILE: NonZero<u16> = NonZero::new(1 << u16::MAX.ilog2()).unwrap();

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone)]
#[derive_where(Debug)]
pub struct Raster {
    pub resolution: Resolution,
    pub appearance: Appearance = Appearance { .. },
    pub tile: NonZero<u16> = NonZero::new(4096).unwrap(),
    #[derive_where(skip(Debug))]
    pub interpreter: Option<InterpreterSettings> = None,
    #[derive_where(skip(Debug))]
    pub render_settings: Option<RenderSettings> = None,
}

#[derive(Debug, Clone)]
pub struct Rasterized {
    pub image: RgbaImage,
    pub pixels_to_page: Affine,
}

#[derive_where(Debug)]
pub struct Renderer<'document> {
    document: &'document Document,
    density: f64,
    tile: NonZero<u16>,
    #[derive_where(skip(Debug))]
    painter: Painter<'document>,
    #[derive_where(skip(Debug))]
    staging: Vec<u8>,
}

impl<'document> Renderer<'document> {
    pub fn new(document: &'document Document, raster: &Raster) -> Result<Self, PdfError> {
        Ok(Self {
            document,
            density: per_point(raster.resolution),
            tile: raster.tile.min(MAX_TILE),
            painter: Painter {
                cache: RenderCache::new(),
                context: RenderContext::new(0, 0),
                resources: Resources::new(),
                interpreter: raster.interpreter.clone().unwrap_or_default(),
                settings: raster.render_settings.unwrap_or_default(),
                appearance: Pipeline::new(&raster.appearance)?,
                prepared: None,
            },
            staging: Vec::new(),
        })
    }

    // --- [PAGE_IMAGES]

    pub fn render(&mut self, index: usize, area: Option<Rect>) -> Result<Rasterized, PdfError> {
        let mut image = RgbaImage::default();
        let pixels_to_page = self.render_into(index, area, &mut image)?;
        Ok(Rasterized { image, pixels_to_page })
    }

    pub fn render_into(&mut self, index: usize, area: Option<Rect>, image: &mut RgbaImage) -> Result<Affine, PdfError> {
        let (page, placement, _, window) = self.window(index, area)?;
        self.rasterize_into(page, placement, window, image)
    }

    pub fn render_fit_into(&mut self, index: usize, edge: NonZero<u16>, image: &mut RgbaImage) -> Result<Affine, PdfError> {
        let page = self.document.page(index)?;
        let (placement, size) = frame(page);
        let density = match size.width.max(size.height) {
            largest if largest > 0.0 => f64::from(edge.get()) / largest,
            _ => self.density,
        };
        let window = Window::new(size.to_rect(), density)?;
        let extent = window.extent.map(|side| side.min(NonZero::<u32>::from(edge).get()));
        self.paint(page, placement, Window { extent, ..window }, density, image)
    }

    pub fn tiles(&mut self, index: usize, area: Option<Rect>) -> Result<impl Iterator<Item = Result<Rasterized, PdfError>>, PdfError> {
        let (page, placement, page_size, viewport) = self.window(index, area)?;
        let tile = self.tile.get();
        let edge = f64::from(tile);
        let Size { width, height } = (page_size * self.density).ceil();
        let axis = |start: f64, extent: u32| {
            let first = (start / edge).floor() * edge;
            let count = ((start - first + f64::from(extent)) / edge).ceil().to_int_saturating::<u32>();
            (first, 0..count * u32::from(extent != 0))
        };
        let [left, top] = [viewport.origin.x, viewport.origin.y];
        let (left_edge, columns) = axis(left, viewport.extent[0]);
        let (top_edge, rows) = axis(top, viewport.extent[1]);
        let band = edge * f64::from(1 + u8::from(tile.is_multiple_of(Tile::WIDTH) && tile <= MAX_TILE.get() / 2));
        let density = self.density;
        let placement = placement.then_scale(density);
        Ok(rows.flat_map(move |row| columns.clone().map(move |column| (column, row))).map(move |(column, row)| {
            let origin = Point::new(f64::from(column).mul_add(edge, left_edge), f64::from(row).mul_add(edge, top_edge));
            let extent = [width - origin.x, height - origin.y].map(|remaining| remaining.min(edge).to_int_saturating::<u16>());
            let band_start = (origin.x / band).floor() * band;
            let scene = Scene { page, placement: placement.then_translate(-Vec2::new(band_start, origin.y)), extent: [(width - band_start).min(band).to_int_saturating::<u16>(), extent[1]] };
            let mut image = RgbaImage::default();
            self.painter.size(&mut image, extent.map(u32::from))?;
            self.painter.draw(scene, ((band_start - origin.x).to_int_saturating::<i32>(), 0), extent, &mut image)?;
            Ok(Rasterized { image, pixels_to_page: Window { origin, extent: extent.map(u32::from) }.pixels_to_page(density) })
        }))
    }

    // --- [RASTERIZATION]

    fn window(&self, index: usize, area: Option<Rect>) -> Result<(&'document Page<'document>, Affine, Size, Window), PdfError> {
        let page = self.document.page(index)?;
        let (placement, size) = frame(page);
        Ok((page, placement, size, Window::new(visible(size.to_rect(), area)?, self.density)?))
    }

    fn rasterize_into(&mut self, page: &'document Page<'document>, placement: Affine, window: Window, image: &mut RgbaImage) -> Result<Affine, PdfError> {
        self.paint(page, placement, window, self.density, image)
    }

    fn paint(&mut self, page: &'document Page<'document>, placement: Affine, window: Window, density: f64, image: &mut RgbaImage) -> Result<Affine, PdfError> {
        self.painter.size(image, window.extent)?;
        let pixels_to_page = window.pixels_to_page(density);
        let placement = placement.then_scale(density).then_translate(-window.origin.to_vec2());
        match window.extent {
            [0, _] | [_, 0] => Ok(pixels_to_page),
            extent => self.paint_rows(page, placement, extent, image).map(|()| pixels_to_page),
        }
    }

    fn paint_rows(&mut self, page: &'document Page<'document>, placement: Affine, [columns, rows]: [u32; 2], image: &mut RgbaImage) -> Result<(), PdfError> {
        let tile = self.tile;
        let side = |remaining: u32| remaining.saturating_cast::<u16>().min(tile.get());
        let draw = |target: &mut Painter<'document>, [x, y]: [u32; 2], pixels: &mut [u8]| {
            let extent = [side(columns - x), side(rows - y)];
            let placement = placement.then_translate(-shift([x, y]));
            target.draw(Scene { page, placement, extent }, (0, 0), extent, pixels)
        };
        let layout = image.sample_layout();
        let row_bytes = layout.height_stride;
        let band_height = usize::from(side(rows));
        let mut bands = iter::zip(positions(rows, tile), image.as_flat_samples_mut().samples.chunks_mut(row_bytes * band_height));
        let copy = |band: &mut [u8], offset: usize, pixels: &[u8], run: usize| {
            iter::zip(band.chunks_exact_mut(row_bytes), pixels.chunks_exact(run)).for_each(|(row, samples)| row[offset..][..run].copy_from_slice(samples));
        };
        let target = &mut self.painter;
        match columns {
            count if count <= NonZero::<u32>::from(tile).get() => bands.try_for_each(|(y, pixels)| draw(target, [0, y], pixels)),
            _ => {
                let tile_bytes = usize::from(tile.get()) * layout.width_stride;
                let scratch = &mut self.staging;
                resize(scratch, tile_bytes * band_height)?;
                bands.try_for_each(|(y, band)| {
                    iter::zip(positions(columns, tile), (0..row_bytes).step_by(tile_bytes)).try_for_each(|(x, offset)| {
                        let run = usize::from(side(columns - x)) * layout.width_stride;
                        let pixels = &mut scratch[..usize::from(side(rows - y)) * run];
                        draw(target, [x, y], pixels)?;
                        copy(band, offset, pixels, run);
                        Ok::<_, PdfError>(())
                    })
                })
            }
        }
    }
}

struct Painter<'document> {
    cache: RenderCache<'document>,
    context: RenderContext,
    resources: Resources,
    interpreter: InterpreterSettings,
    settings: RenderSettings,
    appearance: Pipeline,
    prepared: Option<Scene<'document>>,
}

impl<'document> Painter<'document> {
    fn size(&self, image: &mut RgbaImage, extent: [u32; 2]) -> Result<(), PdfError> {
        size_image(image, extent)?;
        image.set_color_space(self.appearance.encoding)?;
        Ok(())
    }

    fn draw(&mut self, scene: Scene<'document>, offset: (i32, i32), [width, height]: [u16; 2], pixels: &mut [u8]) -> Result<(), PdfError> {
        let pixmap = PixmapMut::new(width, height, pixels).ok_or(PdfError::Raster { width: width.into(), height: height.into() })?;
        let Scene { page, placement, extent: [columns, rows] } = scene;
        (!self.prepared.is_some_and(|previous| ptr::eq(previous.page, page) && previous.placement == placement && previous.extent == scene.extent)).then(|| {
            self.context.reset_and_resize(columns, rows);
            render_into(page, &self.cache, &self.interpreter, &self.settings, &mut self.context, placement);
            self.context.flush();
            self.prepared = Some(scene);
        });
        let background = self.appearance.background;
        self.context.render_with(pixmap, &mut self.resources, RasterizerSettings { target_init: TargetInit::Clear(background), offset, ..RasterizerSettings::default() });
        (background.split().1 < 1.0).then(|| unpremultiply_rgba8(pixels));
        self.appearance.convert(pixels, usize::from(width) * usize::from(Rgba::<u8>::CHANNEL_COUNT))
    }
}

#[derive(Clone, Copy)]
struct Scene<'document> {
    page: &'document Page<'document>,
    placement: Affine,
    extent: [u16; 2],
}

#[derive(Clone, Copy)]
struct Window {
    origin: Point,
    extent: [u32; 2],
}

impl Window {
    fn new(points: Rect, density: f64) -> Result<Self, PdfError> {
        let scaled = points.scale_from_origin(density);
        let pixels = match scaled {
            empty if empty.is_zero_area() => Rect::from_origin_size(empty.origin().floor(), Size::ZERO),
            area => area.expand(),
        };
        let sizes = [pixels.width(), pixels.height()].map(f64::to_int_saturating::<u64>);
        pixels.is_finite().ok_or(PdfError::Area(points))?;
        let extent = sizes.try_map(|side| side.checked_cast::<u32>().ok_or(PdfError::Raster { width: sizes[0], height: sizes[1] }))?;
        Ok(Self { origin: pixels.origin(), extent })
    }

    fn pixels_to_page(self, density: f64) -> Affine { Affine::scale(density.recip()).then_translate(self.origin.to_vec2() / density) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TILE_GEOMETRY]

fn visible(page: Rect, area: Option<Rect>) -> Result<Rect, PdfError> { area.map_or(Ok(page), |area| area.is_finite().then(|| area.abs().intersect(page)).ok_or(PdfError::Area(area))) }

fn positions(end: u32, tile: NonZero<u16>) -> impl Iterator<Item = u32> { (0..end).step_by(NonZero::<usize>::from(tile).get()) }

fn shift([x, y]: [u32; 2]) -> Vec2 { Vec2::new(f64::from(x), f64::from(y)) }

// --- [IMAGE_BUFFERS]

fn size_image(image: &mut RgbaImage, extent: [u32; 2]) -> Result<(), PdfError> {
    let length = samples(extent)?;
    match image.dimensions() {
        current if current == <(u32, u32)>::from(extent) && image.as_raw().len() == length => Ok(()),
        old => {
            let mut pixels = mem::take(image).into_raw();
            let resized = resize(&mut pixels, length);
            let (columns, rows) = resized.as_ref().map_or(old, |()| extent.into());
            *image = RgbaImage::from_raw(columns, rows, pixels).ok_or_else(|| raster_error(extent))?;
            resized.map_err(PdfError::from)
        }
    }
}

fn samples([width, height]: [u32; 2]) -> Result<usize, PdfError> {
    let bytes = u64::from(width) * u64::from(height);
    bytes.checked_mul(u64::from(<Rgba<u8> as Pixel>::CHANNEL_COUNT)).and_then(|length| usize::try_from(length).ok()).ok_or_else(|| raster_error([width, height]))
}

fn resize(pixels: &mut Vec<u8>, length: usize) -> Result<(), ImageError> {
    pixels.try_reserve(length.saturating_sub(pixels.len())).map_err(|source| ImageError::IoError(std::io::Error::other(source)))?;
    pixels.resize(length, 0);
    Ok(())
}

fn raster_error([width, height]: [u32; 2]) -> PdfError { PdfError::Raster { width: width.into(), height: height.into() } }

// --- [EXPORTS] -------------------------------------------------------------------------

pub use appearance::{Appearance, Simulation};
pub use comparison::{Comparison, Difference, difference_tiles, differences};
pub use svg::SvgRenderer;
