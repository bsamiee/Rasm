use core::iter;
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
        let conversion = (display.is_some() || simulation.is_some()).then(|| Conversion::new(display.as_deref(), simulation.as_ref())).transpose()?;
        let encoding = display.as_ref().map_or(Cicp::SRGB, |_| Cicp { primaries: CicpColorPrimaries::Unspecified, transfer: CicpTransferCharacteristics::Unspecified, ..Cicp::SRGB });
        Ok(Self { background: *background, encoding, conversion })
    }

    pub(super) fn convert(&mut self, pixels: &mut [u8], row_bytes: usize) -> Result<(), PdfError> { self.conversion.as_mut().map_or(Ok(()), |conversion| conversion.apply(pixels, row_bytes)) }
}

struct Conversion {
    first: Arc<Transform8BitExecutor>,
    second: Option<(Layout, Arc<Transform8BitExecutor>)>,
    scratch: Vec<u8>,
}

impl Conversion {
    fn new(display: Option<&ColorProfile>, simulation: Option<&Simulation>) -> Result<Self, CmsError> {
        let source = ColorProfile::new_srgb();
        let display = display.unwrap_or(&source);
        (display.color_space == DataColorSpace::Rgb).ok_or(CmsError::InvalidLayout)?;
        let options = |rendering_intent| TransformOptions { rendering_intent, ..TransformOptions::default() };
        let (first, second) = match simulation {
            Some(Simulation { profile, rendering, viewing }) => {
                let channels = (Layout::Gray as u8..=Layout::Inks15 as u8).map(Layout::resolve);
                let layout = iter::chain([Layout::Rgba, Layout::Rgb], channels).find(|&layout| profile.color_space.check_layout(layout).is_ok()).ok_or(CmsError::InvalidLayout)?;
                (source.create_transform_8bit(Layout::Rgba, profile, layout, options(*rendering))?, Some((layout, profile.create_transform_8bit(layout, display, Layout::Rgba, options(*viewing))?)))
            }
            None => (source.create_transform_8bit(Layout::Rgba, display, Layout::Rgba, options(RenderingIntent::RelativeColorimetric))?, None),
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
            iter::zip(row.as_chunks_mut::<{ Layout::Rgba.channels() }>().0, display.as_chunks::<{ Layout::Rgba.channels() }>().0).for_each(|(pixel, &[red, green, blue, _])| {
                *pixel = match pixel[Layout::Rgba.a_i()] {
                    0 => [0; Layout::Rgba.channels()],
                    alpha => [red, green, blue, alpha],
                };
            });
            Ok(())
        })
    }
}
