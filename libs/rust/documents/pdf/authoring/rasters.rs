use core::cell::OnceCell;
use core::iter;
use std::io::Cursor;
use std::sync::Arc;

use fast_image_resize::images::{self, ImageRef};
use fast_image_resize::{PixelType, ResizeOptions, Resizer};
use image::{ImageFormat, RgbaImage};
use itertools::Itertools as _;
use krilla::Data;
use krilla::image::{BitsPerComponent, CustomImage, Image, ImageColorspace};
use kurbo::Size;
use nonempty_collections::NonEmptyIterator;
use rasm_drawing::Resolution;
use tiff::decoder::ifd::Value;
use tiff::decoder::{Decoder, Limits};
use tiff::tags::{ResolutionUnit, SampleFormat, Tag};
use tiff::{ColorType, TiffError, TiffFormatError, TiffResult, TiffUnsupportedError};
use uom::si::f64::Length;
use uom::si::length::{centimeter, inch, point_computer};

use crate::document::per_point;
use crate::{PdfError, Refusal};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Hash)]
pub(super) struct Frame {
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

pub(super) enum Raster {
    Encoded { image: Image, bytes: Arc<[u8]>, pixels: OnceCell<RgbaImage> },
    Frame(Frame),
    Pixels(RgbaImage),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

pub(super) fn raster(bytes: &Arc<[u8]>) -> Result<Raster, PdfError> {
    let encoded = |read: fn(Data, bool) -> Result<Image, String>| {
        let shared: Arc<dyn AsRef<[u8]> + Send + Sync> = Arc::new(bytes.clone());
        read(shared.into(), false)
            .map(|image| Raster::Encoded { image, bytes: bytes.clone(), pixels: OnceCell::new() })
            .map_err(|message| PdfError::Named { name: message.into(), refusal: Refusal::Decode })
    };
    match image::guess_format(bytes)? {
        ImageFormat::Tiff => frames(bytes)?.next().0.map(|(_, raster)| raster),
        ImageFormat::Png => encoded(Image::from_png),
        ImageFormat::Jpeg => encoded(Image::from_jpeg),
        format => Ok(Raster::Pixels(image::load_from_memory_with_format(bytes, format)?.into_rgba8())),
    }
}

pub(super) fn frames(tiff: &[u8]) -> Result<impl NonEmptyIterator<Item = Result<(TiffResult<Size>, Raster), PdfError>>, PdfError> {
    fn paper(reader: &mut Decoder<Cursor<&[u8]>>, size: (u32, u32)) -> TiffResult<Size> {
        let unit = match reader.find_tag_unsigned(Tag::ResolutionUnit)?.map_or(Some(ResolutionUnit::Inch), ResolutionUnit::from_u16) {
            Some(ResolutionUnit::Inch) => Ok(Length::new::<inch>(1.0)),
            Some(ResolutionUnit::Centimeter) => Ok(Length::new::<centimeter>(1.0)),
            _ => Err(TiffFormatError::InvalidTag),
        }?;
        let [across, down] = [(size.0, Tag::XResolution), (size.1, Tag::YResolution)].try_map(|(pixels, tag)| {
            let density = match reader.get_tag(tag)? {
                Value::Rational(numerator, denominator) => f64::from(numerator) / f64::from(denominator),
                other => other.into_f64()?,
            };
            (density.is_normal() && density.is_sign_positive()).ok_or(TiffFormatError::InvalidTag)?;
            Ok::<_, TiffError>((unit * (f64::from(pixels) / density)).get::<point_computer>())
        })?;
        Ok(Size::new(across, down))
    }

    let decoded = |reader: &mut Decoder<Cursor<&[u8]>>| -> TiffResult<(TiffResult<Size>, Raster)> {
        let size @ (width, _) = reader.dimensions()?;
        let color = reader.colortype()?;
        let (color_space, components): (_, u8) = match color {
            ColorType::Gray(_) | ColorType::GrayA(_) | ColorType::Multiband { num_samples: 2, .. } => Ok((ImageColorspace::Luma, 1)),
            ColorType::RGB(_) | ColorType::RGBA(_) => Ok((ImageColorspace::Rgb, 3)),
            ColorType::CMYK(_) | ColorType::CMYKA(_) => Ok((ImageColorspace::Cmyk, 4)),
            other => Err(TiffUnsupportedError::UnsupportedColorType(other)),
        }?;

        let layout = reader.image_buffer_layout()?;
        (layout.sample_format == SampleFormat::Uint).ok_or_else(|| TiffUnsupportedError::UnsupportedSampleFormat(vec![layout.sample_format]))?;
        let depth = color.bit_depth();
        let bits_per_component = match depth {
            1 | 2 | 4 | 8 => Ok(BitsPerComponent::Eight),
            16 => Ok(BitsPerComponent::Sixteen),
            _ => Err(TiffUnsupportedError::UnsupportedBitsPerChannel(depth)),
        }?;

        let mut bytes = vec![0; layout.complete_len];
        reader.read_image_bytes(&mut bytes)?;
        let channels = usize::from(color.num_samples());
        let row = usize::try_from(width)?
            * match layout.planes {
                1 => channels,
                _ => 1,
            };
        let bytes = match depth {
            1 | 2 | 4 => {
                let mask = u8::MAX >> (8 - depth);
                layout
                    .row_stride
                    .into_iter()
                    .flat_map(|stride| bytes.chunks_exact(stride.get()))
                    .flat_map(|line| line.iter().cartesian_product(1..=8 / depth).take(row))
                    .map(|(&byte, position)| (byte.rotate_left(u32::from(position * depth)) & mask) * (u8::MAX / mask))
                    .collect()
            }
            16 => big_endian(bytes),
            _ => bytes,
        };

        let sample = usize::from(depth.div_ceil(8));
        let painted = usize::from(components) * sample;
        let (color_channel, alpha_channel) = match (layout.planes, channels * sample) {
            (1, stride) if stride == painted => (bytes, None),
            (1, stride) => {
                let pixels = bytes.chunks_exact(stride).map(|pixel| pixel.split_at(painted));
                (pixels.clone().flat_map(|(samples, _)| samples).copied().collect(), Some(pixels.flat_map(|(_, alpha)| alpha).copied().collect()))
            }
            (planes, _) => {
                let stride = bytes.len() / planes;
                let (samples, alpha) = bytes.split_at(usize::from(components) * stride);
                (interleaved(samples, stride, sample), (!alpha.is_empty()).then(|| alpha.to_vec()))
            }
        };
        let icc_profile = reader.find_tag(Tag::IccProfile)?.map(Value::into_u8_vec).transpose()?.map(Data::from);
        Ok((paper(reader, size), Raster::Frame(Frame { color_channel: color_channel.into(), alpha_channel: alpha_channel.map(Data::from), bits_per_component, size, icc_profile, color_space })))
    };

    let mut reader = Decoder::new(Cursor::new(tiff))?.with_limits(Limits::unlimited());
    let first = decoded(&mut reader).map_err(PdfError::from);
    Ok(nonempty_collections::iter::once(first).chain(iter::from_fn(move || reader.more_images().then(|| reader.next_image().and_then(|()| decoded(&mut reader)).map_err(PdfError::from)))))
}

fn big_endian(bytes: Vec<u8>) -> Vec<u8> {
    #[cfg(target_endian = "little")]
    let bytes = {
        let mut payload = bytes;
        payload.as_chunks_mut::<2>().0.iter_mut().for_each(|pair| pair.reverse());
        payload
    };
    bytes
}

fn interleaved(samples: &[u8], stride: usize, width: usize) -> Vec<u8> {
    (0..stride).step_by(width).flat_map(|offset| samples.chunks_exact(stride).flat_map(move |plane| plane[offset..offset + width].iter().copied())).collect()
}

// --- [EMBEDDING]

#[must_use]
pub(super) fn target(raster: &Raster, placed: Size, cap: Option<Resolution>) -> (u32, u32) {
    let (width, height) = match raster {
        Raster::Encoded { image, .. } => image.size(),
        Raster::Frame(frame) => frame.size,
        Raster::Pixels(pixels) => pixels.dimensions(),
    };
    cap.map_or((width, height), |density| {
        let scale = per_point(density);
        let limited = |pixels: u32, paper: f64| (paper * scale).ceil().to_int_saturating::<u32>().clamp(1, pixels.max(1));
        (limited(width, placed.width), limited(height, placed.height))
    })
}

pub(super) fn image(raster: &Raster, (across, down): (u32, u32), resizer: &mut Resizer) -> Result<Image, PdfError> {
    let mut rgba = |source: &RgbaImage| {
        let pixels = match source.dimensions() {
            dimensions if dimensions == (across, down) => source.as_raw().clone(),
            _ => {
                let mut pixels = RgbaImage::new(across, down);
                resizer.resize(source, &mut pixels, None::<&ResizeOptions>)?;
                pixels.into_raw()
            }
        };
        Ok::<_, PdfError>(Image::from_rgba8(pixels, across, down))
    };

    match raster {
        Raster::Encoded { image, .. } if image.size() == (across, down) => Ok(image.clone()),
        Raster::Encoded { bytes, pixels, .. } => rgba(pixels.get_or_try_init(|| image::load_from_memory(bytes).map(image::DynamicImage::into_rgba8))?),
        Raster::Pixels(source) => rgba(source),
        Raster::Frame(held) => {
            let (width, height) = held.size;
            let mut scaled = |pixel_type: PixelType, samples: &[u8]| -> Result<Vec<u8>, PdfError> {
                let source = ImageRef::new(width, height, samples, pixel_type)?;
                let mut output = images::Image::new(across, down, pixel_type);
                resizer.resize(&source, &mut output, &ResizeOptions::new().use_alpha(false))?;
                Ok(output.into_vec())
            };
            let mut plane = |channel: &Data, space: ImageColorspace| -> Result<Data, PdfError> {
                let [byte, word] = match space {
                    ImageColorspace::Luma => [PixelType::U8, PixelType::U16],
                    ImageColorspace::Rgb => [PixelType::U8x3, PixelType::U16x3],
                    ImageColorspace::Cmyk => [PixelType::U8x4, PixelType::U16x4],
                };
                match held.bits_per_component {
                    BitsPerComponent::Eight => scaled(byte, channel.as_ref()).map(Data::from),
                    BitsPerComponent::Sixteen => {
                        let samples = channel.as_ref().as_chunks::<2>().0.iter().copied().map(u16::from_be_bytes).collect::<Vec<_>>();
                        scaled(word, bytemuck::cast_slice(&samples)).map(big_endian).map(Data::from)
                    }
                }
            };
            let frame = (held.size != (across, down))
                .then(|| {
                    Ok::<_, PdfError>(Frame {
                        color_channel: plane(&held.color_channel, held.color_space)?,
                        alpha_channel: held.alpha_channel.as_ref().map(|alpha| plane(alpha, ImageColorspace::Luma)).transpose()?,
                        size: (across, down),
                        ..held.clone()
                    })
                })
                .transpose()?
                .unwrap_or_else(|| held.clone());
            frame.color_channel().len().checked_cast::<u32>().ok_or_else(|| PdfError::Raster { width: across.into(), height: down.into() })?;
            Image::from_custom(frame, false).map_err(|message| PdfError::Named { name: message.into(), refusal: Refusal::Decode })
        }
    }
}
