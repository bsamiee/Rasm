use std::sync::Arc;

use color::{AlphaColor, Srgb, palette};
use image::metadata::{Cicp, CicpColorPrimaries, CicpTransferCharacteristics};
use moxcms::{CmsError, ColorProfile, DataColorSpace, Layout, RenderingIntent, Transform8BitExecutor, TransformOptions};

use super::resize;
use crate::PdfError;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [COLOR_PROFILES]

#[derive(Debug, Clone, Default)]
pub struct Appearance {
    pub background: AlphaColor<Srgb> = palette::css::WHITE,
    pub display: Option<Arc<ColorProfile>> = None,
    pub simulation: Option<Simulation> = None,
}

#[derive(Debug, Clone)]
pub struct Simulation {
    pub profile: Arc<ColorProfile>,
    pub rendering: RenderingIntent,
    pub viewing: RenderingIntent = RenderingIntent::RelativeColorimetric,
}

// --- [PIXEL_CONVERSION]

pub(super) struct Pipeline {
    pub(super) background: AlphaColor<Srgb>,
    pub(super) encoding: Cicp,
    conversion: Option<Conversion>,
}

impl Pipeline {
    pub(super) fn new(Appearance { background, display, simulation }: &Appearance) -> Result<Self, CmsError> {
        let conversion = (display.is_some() || simulation.is_some())
            .then(|| {
                let srgb = ColorProfile::new_srgb();
                let target = display.as_deref().unwrap_or(&srgb);
                (target.color_space == DataColorSpace::Rgb).then_some(()).ok_or(CmsError::InvalidLayout)?;
                let device = simulation.as_ref().map(|proof| (proof.profile.as_ref(), proof.rendering));
                let viewing = simulation.as_ref().map_or(RenderingIntent::RelativeColorimetric, |proof| proof.viewing);
                Conversion::new(&srgb, device, target, viewing)
            })
            .transpose()?;
        let encoding = display.as_ref().map_or(Cicp::SRGB, |_| Cicp { primaries: CicpColorPrimaries::Unspecified, transfer: CicpTransferCharacteristics::Unspecified, ..Cicp::SRGB });
        Ok(Self { background: *background, encoding, conversion })
    }

    pub(super) fn convert(&mut self, pixels: &mut [u8], row_bytes: usize) -> Result<(), PdfError> {
        self.conversion.as_mut().map(|conversion| conversion.apply(pixels, row_bytes)).transpose()?;
        Ok(())
    }
}

struct Conversion {
    first: Arc<Transform8BitExecutor>,
    second: Option<(Layout, Arc<Transform8BitExecutor>)>,
    scratch: Vec<u8>,
}

impl Conversion {
    fn new(source: &ColorProfile, simulation: Option<(&ColorProfile, RenderingIntent)>, display: &ColorProfile, viewing: RenderingIntent) -> Result<Self, CmsError> {
        let options = |rendering_intent| TransformOptions { rendering_intent, ..TransformOptions::default() };
        let (first, second) = match simulation {
            Some((device, rendering)) => {
                let layout = [
                    Layout::Rgba,
                    Layout::Rgb,
                    Layout::Gray,
                    Layout::GrayAlpha,
                    Layout::Inks5,
                    Layout::Inks6,
                    Layout::Inks7,
                    Layout::Inks8,
                    Layout::Inks9,
                    Layout::Inks10,
                    Layout::Inks11,
                    Layout::Inks12,
                    Layout::Inks13,
                    Layout::Inks14,
                    Layout::Inks15,
                ]
                .into_iter()
                .find(|&layout| device.color_space.check_layout(layout).is_ok())
                .ok_or(CmsError::InvalidLayout)?;
                (source.create_transform_8bit(Layout::Rgba, device, layout, options(rendering))?, Some((layout, device.create_transform_8bit(layout, display, Layout::Rgba, options(viewing))?)))
            }
            None => (source.create_transform_8bit(Layout::Rgba, display, Layout::Rgba, options(viewing))?, None),
        };
        Ok(Self { first, second, scratch: Vec::new() })
    }

    fn apply(&mut self, pixels: &mut [u8], row_bytes: usize) -> Result<(), PdfError> {
        let device_bytes = self.second.as_ref().map_or(0, |(layout, _)| row_bytes / Layout::Rgba.channels() * layout.channels());
        resize(&mut self.scratch, row_bytes + device_bytes)?;
        let (display, device) = self.scratch.split_at_mut(row_bytes);
        pixels.chunks_exact_mut(row_bytes).try_for_each(|row| {
            match &self.second {
                Some((_, second)) => {
                    self.first.transform(row, device)?;
                    second.transform(device, display)?;
                }
                None => self.first.transform(row, display)?,
            }
            copy_color(row, display);
            Ok(())
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn copy_color(row: &mut [u8], display: &[u8]) {
    let (pixels, _) = row.as_chunks_mut::<4>();
    pixels.iter_mut().zip(display.as_chunks::<4>().0).for_each(|(pixel, &[red, green, blue, _])| {
        let straight = match pixel[3] {
            0 => [0; 3],
            _ => [red, green, blue],
        };
        pixel[..3].copy_from_slice(&straight);
    });
}
