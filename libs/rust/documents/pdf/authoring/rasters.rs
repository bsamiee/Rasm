use std::io::Cursor;
use std::sync::Arc;

use fast_image_resize::images::{self, ImageRef};
use fast_image_resize::{PixelType, ResizeOptions, Resizer};
use image::{ImageFormat, RgbaImage};
use krilla::Data;
use krilla::image::{BitsPerComponent, CustomImage, Image, ImageColorspace};
use kurbo::Size;
use nonempty_collections::NonEmptyIterator;
use rasm_drawing::Resolution;
use tiff::decoder::ifd::Value;
use tiff::decoder::{Decoder, DecodingResult, Limits};
use tiff::tags::{PlanarConfiguration, ResolutionUnit, Tag};
use tiff::{ColorType, TiffError, TiffFormatError, TiffResult, TiffUnsupportedError};
use uom::si::f64::{Length, Ratio};
use uom::si::length::{centimeter, inch, point_computer};
use uom::si::ratio::ratio;

use crate::{PdfError, Refusal};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Hash)]
pub(crate) struct Frame {
    color_channel: Data,
    alpha_channel: Option<Data>,
    bits_per_component: BitsPerComponent,
    size: (u32, u32),
    icc_profile: Option<Data>,
    color_space: ImageColorspace,
}

impl CustomImage for Frame {
    fn color_channel(&self) -> &[u8] { self.color_channel.as_ref() }

    fn alpha_channel(&self) -> Option<&[u8]> { self.alpha_channel.as_ref().map(Data::as_ref) }

    fn bits_per_component(&self) -> BitsPerComponent { self.bits_per_component }

    fn size(&self) -> (u32, u32) { self.size }

    fn icc_profile(&self) -> Option<&[u8]> { self.icc_profile.as_ref().map(Data::as_ref) }

    fn color_space(&self) -> ImageColorspace { self.color_space }
}

pub(crate) enum Raster {
    Encoded { image: Image, bytes: Arc<[u8]> },
    Frame(Frame),
    Pixels(RgbaImage),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn raster(bytes: &Arc<[u8]>) -> Result<Raster, PdfError> {
    let encoded = |read: fn(Data, bool) -> Result<Image, String>| {
        let shared: Arc<dyn AsRef<[u8]> + Send + Sync> = Arc::new(Arc::clone(bytes));
        read(shared.into(), false).map(|image| Raster::Encoded { image, bytes: Arc::clone(bytes) }).map_err(|message| PdfError::Named { name: message.into(), refusal: Refusal::Decode })
    };
    match image::guess_format(bytes)? {
        ImageFormat::Tiff => frames(bytes)?.next().0.map(|(_, raster)| raster),
        ImageFormat::Png => encoded(Image::from_png),
        ImageFormat::Jpeg => encoded(Image::from_jpeg),
        format => Ok(Raster::Pixels(image::load_from_memory_with_format(bytes, format)?.into_rgba8())),
    }
}

pub(crate) fn frames(tiff: &[u8]) -> Result<impl NonEmptyIterator<Item = Result<(Size, Raster), PdfError>>, PdfError> {
    let decoded = |reader: &mut Decoder<Cursor<&[u8]>>| -> TiffResult<(Size, Raster)> {
        let size @ (width, height) = reader.dimensions()?;
        let color = reader.colortype()?;
        let (color_space, components) = match color {
            ColorType::Gray(_) | ColorType::GrayA(_) | ColorType::Multiband { num_samples: 2, .. } => (ImageColorspace::Luma, 1),
            ColorType::RGB(_) | ColorType::RGBA(_) => (ImageColorspace::Rgb, 3),
            ColorType::CMYK(_) | ColorType::CMYKA(_) => (ImageColorspace::Cmyk, 4),
            other => return Err(TiffUnsupportedError::UnsupportedColorType(other).into()),
        };
        let layout = reader.image_buffer_layout()?;
        (layout.planes == 1).ok_or(TiffUnsupportedError::UnsupportedPlanarConfig(Some(PlanarConfiguration::Planar)))?;
        let unit = match reader.find_tag_unsigned(Tag::ResolutionUnit)?.map_or(Some(ResolutionUnit::Inch), ResolutionUnit::from_u16) {
            Some(ResolutionUnit::Inch) => Length::new::<inch>(1.0),
            Some(ResolutionUnit::Centimeter) => Length::new::<centimeter>(1.0),
            _ => return Err(TiffFormatError::InvalidTag.into()),
        };
        let [across, down] = [(width, Tag::XResolution), (height, Tag::YResolution)].try_map(|(pixels, tag)| {
            let density = match reader.get_tag(tag)? {
                Value::Rational(numerator, denominator) => f64::from(numerator) / f64::from(denominator),
                other => other.into_f64()?,
            };
            (density.is_normal() && density.is_sign_positive()).ok_or(TiffFormatError::InvalidTag)?;
            Ok::<_, TiffError>((unit * (f64::from(pixels) / density)).get::<point_computer>())
        })?;
        let icc_profile = reader.find_tag(Tag::IccProfile)?.map(Value::into_u8_vec).transpose()?.map(Data::from);
        let mut buffer = DecodingResult::U8(Vec::new());
        reader.read_image_to_buffer(&mut buffer)?;
        let depth = color.bit_depth();
        let [pixel, painted] = [color.num_samples(), components].map(|samples| usize::from(samples) * usize::from(depth.div_ceil(8)));
        let (bytes, bits_per_component) = match (buffer, depth) {
            (DecodingResult::U8(bytes), 8) => (bytes, BitsPerComponent::Eight),
            (DecodingResult::U8(packed), 1 | 2 | 4) => {
                let row = usize::try_from(width)? * pixel;
                let mask = u8::MAX >> (8 - depth);
                let unpacked = move |&byte: &u8| (1..=8 / depth).map(move |position| (byte.rotate_left(u32::from(position * depth)) & mask) * (u8::MAX / mask));
                let lines = layout.row_stride.into_iter().flat_map(|stride| packed.chunks_exact(stride.get()));
                (lines.flat_map(|line| line.iter().flat_map(unpacked).take(row)).collect(), BitsPerComponent::Eight)
            }
            (DecodingResult::U16(wide), 16) => (wide.iter().flat_map(|sample| sample.to_be_bytes()).collect(), BitsPerComponent::Sixteen),
            _ => return Err(TiffUnsupportedError::UnsupportedBitsPerChannel(depth).into()),
        };
        let (color_channel, alpha_channel) = if pixel == painted {
            (bytes.into(), None)
        } else {
            let [mut colors, mut alphas] = [painted, pixel - painted].map(|taken| Vec::with_capacity(bytes.len() / pixel * taken));
            for (channels, alpha) in bytes.chunks_exact(pixel).map(|samples| samples.split_at(painted)) {
                colors.extend_from_slice(channels);
                alphas.extend_from_slice(alpha);
            }
            (colors.into(), Some(alphas.into()))
        };
        Ok((Size::new(across, down), Raster::Frame(Frame { color_channel, alpha_channel, bits_per_component, size, icc_profile, color_space })))
    };
    let mut reader = Decoder::new(Cursor::new(tiff))?.with_limits(Limits::unlimited());
    let first = decoded(&mut reader).map_err(PdfError::from);
    Ok(nonempty_collections::iter::once(first).chain(gen move {
        while reader.more_images() {
            yield reader.next_image().and_then(|()| decoded(&mut reader)).map_err(PdfError::from);
        }
    }))
}

#[must_use]
pub(crate) fn target(raster: &Raster, placed: Size, cap: Option<Resolution>) -> (u32, u32) {
    let (width, height) = match raster {
        Raster::Encoded { image, .. } => image.size(),
        Raster::Frame(frame) => frame.size,
        Raster::Pixels(pixels) => pixels.dimensions(),
    };
    cap.map_or((width, height), |density| {
        let limited = |pixels: u32, paper: f64| {
            let measure: Ratio = Length::new::<point_computer>(paper) * *density;
            measure.get::<ratio>().ceil().to_int_saturating::<u32>().clamp(1, pixels.max(1))
        };
        (limited(width, placed.width), limited(height, placed.height))
    })
}

pub(crate) fn image(raster: &Raster, (across, down): (u32, u32), resizer: &mut Resizer) -> Result<Image, PdfError> {
    match raster {
        Raster::Encoded { image, .. } if image.size() == (across, down) => Ok(image.clone()),
        Raster::Encoded { bytes, .. } => image(&Raster::Pixels(image::load_from_memory(bytes)?.into_rgba8()), (across, down), resizer),
        Raster::Pixels(source) => {
            let mut pixels = RgbaImage::new(across, down);
            resizer.resize(source, &mut pixels, None::<&ResizeOptions>)?;
            Ok(Image::from_rgba8(pixels.into_raw(), across, down))
        }
        Raster::Frame(held) => {
            let (width, height) = held.size;
            let mut scaled = |pixel_type: PixelType, samples: &[u8]| -> Result<Vec<u8>, PdfError> {
                let source = ImageRef::new(width, height, samples, pixel_type)?;
                let mut output = images::Image::new(across, down, pixel_type);
                resizer.resize(&source, &mut output, &ResizeOptions::new().use_alpha(false))?;
                Ok(output.into_vec())
            };
            let mut plane = |channel: &Data, space: ImageColorspace| {
                let [byte, word] = match space {
                    ImageColorspace::Luma => [PixelType::U8, PixelType::U16],
                    ImageColorspace::Rgb => [PixelType::U8x3, PixelType::U16x3],
                    ImageColorspace::Cmyk => [PixelType::U8x4, PixelType::U16x4],
                };
                match held.bits_per_component {
                    BitsPerComponent::Eight => scaled(byte, channel.as_ref()).map(Data::from),
                    BitsPerComponent::Sixteen => {
                        let samples = channel.as_ref().as_chunks::<2>().0.iter().map(|&pair| u16::from_be_bytes(pair)).collect::<Vec<_>>();
                        scaled(word, bytemuck::cast_slice(&samples)).map(|bytes| Data::from(bytemuck::cast_slice::<_, u16>(&bytes).iter().flat_map(|sample| sample.to_be_bytes()).collect::<Vec<_>>()))
                    }
                }
            };
            let frame = if held.size == (across, down) {
                held.clone()
            } else {
                Frame {
                    color_channel: plane(&held.color_channel, held.color_space)?,
                    alpha_channel: held.alpha_channel.as_ref().map(|alpha| plane(alpha, ImageColorspace::Luma)).transpose()?,
                    size: (across, down),
                    ..held.clone()
                }
            };
            frame.color_channel().len().checked_cast::<u32>().ok_or_else(|| PdfError::Raster { width: across.into(), height: down.into() })?;
            Image::from_custom(frame, false).map_err(|message| PdfError::Named { name: message.into(), refusal: Refusal::Decode })
        }
    }
}
