use std::sync::Arc;

use color::{AlphaColor, Srgb, palette};
use image::metadata::{Cicp, CicpColorPrimaries, CicpTransferCharacteristics};
use moxcms::{CmsError, ColorProfile, DataColorSpace, Layout, RenderingIntent, Transform8BitExecutor, TransformOptions};

use super::resize;
use crate::PdfError;
use crate::conformance::OutputIntent;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub enum Appearance {
    Screen { background: AlphaColor<Srgb> },
    Press { intent: OutputIntent, rendering: RenderingIntent },
    Profiled {
        background: AlphaColor<Srgb>,
        display: Option<Arc<ColorProfile>>,
        simulation: Option<Simulation>,
    },
}

#[derive(Debug, Clone)]
pub struct Simulation {
    pub profile: Arc<ColorProfile>,
    pub rendering: RenderingIntent,
    pub viewing: RenderingIntent = RenderingIntent::RelativeColorimetric,
}

pub(super) struct Pipeline {
    pub(super) background: AlphaColor<Srgb>,
    pub(super) encoding: Cicp,
    conversion: Option<Conversion>,
}

struct Conversion {
    first: Arc<Transform8BitExecutor>,
    second: Option<(Layout, Arc<Transform8BitExecutor>)>,
    scratch: Vec<u8>,
}

impl Pipeline {
    pub(super) fn new(appearance: &Appearance) -> Result<Self, CmsError> {
        match appearance {
            Appearance::Screen { background } => Ok(Self { background: *background, encoding: Cicp::SRGB, conversion: None }),
            Appearance::Press { intent, rendering } => {
                let screen = ColorProfile::new_srgb();
                let conversion = Conversion::new(&screen, Some((&intent.profile, *rendering)), &screen, RenderingIntent::RelativeColorimetric)?;
                Ok(Self { background: palette::css::WHITE, encoding: Cicp::SRGB, conversion: Some(conversion) })
            }
            Appearance::Profiled { background, display, simulation } => {
                let conversion = (display.is_some() || simulation.is_some()).then(|| {
                    let screen = ColorProfile::new_srgb();
                    let target = display.as_deref().unwrap_or(&screen);
                    (target.color_space == DataColorSpace::Rgb).then_some(()).ok_or(CmsError::InvalidLayout)?;
                    Conversion::new(
                        &screen,
                        simulation.as_ref().map(|proof| (proof.profile.as_ref(), proof.rendering)),
                        target,
                        simulation.as_ref().map_or(RenderingIntent::RelativeColorimetric, |proof| proof.viewing),
                    )
                }).transpose()?;
                let encoding = match display {
                    Some(_) => Cicp { primaries: CicpColorPrimaries::Unspecified, transfer: CicpTransferCharacteristics::Unspecified, ..Cicp::SRGB },
                    None => Cicp::SRGB,
                };
                Ok(Self { background: *background, encoding, conversion })
            }
        }
    }

    pub(super) fn convert(&mut self, pixels: &mut [u8], row_bytes: usize) -> Result<(), PdfError> {
        self.conversion.as_mut().map(|conversion| conversion.apply(pixels, row_bytes, self.background.split().1 >= 1.0)).transpose()?;
        Ok(())
    }
}

impl Conversion {
    fn new(source: &ColorProfile, simulation: Option<(&ColorProfile, RenderingIntent)>, display: &ColorProfile, viewing: RenderingIntent) -> Result<Self, CmsError> {
        let options = |rendering_intent| TransformOptions { rendering_intent, ..TransformOptions::default() };
        let (first, second) = match simulation {
            Some((device, rendering)) => {
                let layout = layout(device.color_space)?;
                (
                    source.create_transform_8bit(Layout::Rgba, device, layout, options(rendering))?,
                    Some((layout, device.create_transform_8bit(layout, display, Layout::Rgba, options(viewing))?)),
                )
            }
            None => (source.create_transform_8bit(Layout::Rgba, display, Layout::Rgba, options(viewing))?, None),
        };
        Ok(Self { first, second, scratch: Vec::new() })
    }

    fn apply(&mut self, pixels: &mut [u8], row_bytes: usize, opaque: bool) -> Result<(), PdfError> {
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
            match opaque {
                true => row.copy_from_slice(display),
                false => row.as_chunks_mut::<4>().0.iter_mut().zip(display.as_chunks::<4>().0).for_each(|([r, g, b, alpha], &[red, green, blue, _])| {
                    [*r, *g, *b] = match *alpha { 0 => [0; 3], _ => [red, green, blue] };
                }),
            }
            Ok(())
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn layout(space: DataColorSpace) -> Result<Layout, CmsError> {
    [
        Layout::Rgba, Layout::Rgb, Layout::Gray, Layout::GrayAlpha, Layout::Inks5, Layout::Inks6, Layout::Inks7, Layout::Inks8, Layout::Inks9,
        Layout::Inks10, Layout::Inks11, Layout::Inks12, Layout::Inks13, Layout::Inks14, Layout::Inks15,
    ]
    .into_iter().find(|&layout| space.check_layout(layout).is_ok()).ok_or(CmsError::InvalidLayout)
}
