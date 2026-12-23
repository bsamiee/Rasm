use core::assert_matches;
use core::num::NonZero;

use approx::assert_abs_diff_eq;
use color::{AlphaColor, Srgb};
use image_compare::Algorithm;
use kurbo::{Point, Rect};
use moxcms::{ColorProfile, Layout, RenderingIntent, TransformOptions};
use rasm_pdf::proofs::{Appearance, Raster, compare, render, render_window};
use rasm_pdf::{PdfError, Subject};
use rstest::rstest;

use crate::errors::Failure;
use crate::fixtures::{cmyk_intent, raster, raw_pdf};

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::exact_divisor(20)]
#[case::partial_edges(32)]
fn render_tiles_match_whole_page_including_boundary_pixels(#[case] tile: u16) -> Result<(), Failure> {
    let doc = raw_pdf([b"0 1 0 rg 20 20 160 60 re f 1 0 1 rg 40 40 20 20 re f"])?;
    let options = raster(72.0)?;
    let whole = render(&doc, 0, &options)?;
    let tiled = render(&doc, 0, &Raster { tile: NonZero::new(tile).ok_or(core::panic::Location::caller())?, ..options })?;
    assert_eq!(whole.dimensions(), (200, 100));
    assert_eq!(tiled.dimensions(), whole.dimensions(), "tile size {tile}");
    let mismatch = tiled.enumerate_pixels().zip(whole.pixels()).find_map(|((x, y, got), want)| (got != want).then_some((x, y, got, want)));
    assert_eq!(mismatch, None, "first mismatched pixel for tile size {tile}");
    assert_eq!(whole.get_pixel(2, 2).0, [255, 255, 255, 255]);
    assert_eq!(whole.get_pixel(80, 30).0, [0, 255, 0, 255]);
    assert_eq!(whole.get_pixel(45, 45).0, [255, 0, 255, 255]);
    Ok(())
}

#[test]
fn render_screen_background_and_resolution_are_physical() -> Result<(), Failure> {
    let doc = raw_pdf([b"0 1 0 rg 20 20 160 60 re f"])?;
    let bg = AlphaColor::<Srgb>::new([0.0, 0.0, 1.0, 1.0]);
    let (screen, origin) = render_window(&doc, 0, &Raster { appearance: Some(Appearance::Screen { background: bg }), ..raster(144.0)? }, Some(Rect::new(0.0, 0.0, 200.0, 100.0)))?;
    assert_eq!(origin, Point::ORIGIN);
    assert_eq!(screen.dimensions(), (400, 200));
    assert_eq!(screen.get_pixel(2, 2).0, [0, 0, 255, 255]);
    assert_eq!(screen.get_pixel(80, 60).0, [0, 255, 0, 255]);
    assert_matches!(render(&doc, 3, &raster(72.0)?), Err(PdfError::Page { index: 3, count: 1 }));
    Ok(())
}

#[test]
fn render_press_proof_agrees_with_icc_engine_on_known_rgb_samples() -> Result<(), Failure> {
    let doc = raw_pdf([b"1 0 0 rg 20 20 60 60 re f 0 1 0 rg 120 20 60 60 re f"])?;
    let intent = cmyk_intent()?;
    let press_profile: &ColorProfile = &intent.profile;
    let srgb = ColorProfile::new_srgb();
    let options = TransformOptions { rendering_intent: RenderingIntent::RelativeColorimetric, ..TransformOptions::default() };
    let to_press = srgb.create_transform_8bit(Layout::Rgba, press_profile, Layout::Rgba, options)?;
    let to_screen = press_profile.create_transform_8bit(Layout::Rgba, &srgb, Layout::Rgba, options)?;
    let samples = [255, 255, 255, 255, 255, 0, 0, 255, 0, 255, 0, 255];
    let mut inks = [0; 12];
    let mut expected = [0; 12];
    to_press.transform(&samples, &mut inks)?;
    to_screen.transform(&inks, &mut expected)?;
    let press = render(&doc, 0, &Raster { appearance: Some(Appearance::Press { intent, rendering: RenderingIntent::RelativeColorimetric }), ..raster(72.0)? })?;
    assert_eq!(press.dimensions(), (200, 100));
    assert_eq!([press.get_pixel(5, 5).0, press.get_pixel(40, 50).0, press.get_pixel(140, 50).0].as_flattened(), &expected);
    assert_ne!(expected, samples);
    Ok(())
}

#[test]
fn compare_scores_identical_pages_as_one_and_penalizes_shifted_geometry() -> Result<(), Failure> {
    let source = raw_pdf([b"0 0 0 rg 10 10 40 40 re f", b"0 0 0 rg 50 50 40 40 re f"])?;
    let raster = raster(72.0)?;
    let same = compare([(&source, 0), (&source, 0)], &raster, &Algorithm::MSSIMSimple)?;
    assert_abs_diff_eq!(same.score, 1.0, epsilon = 1.0e-6);
    let shifted = compare([(&source, 0), (&source, 1)], &raster, &Algorithm::MSSIMSimple)?;
    assert!(shifted.score < 0.95, "nonoverlapping shapes score {}", shifted.score);
    assert_matches!(
        compare([(&source, 4), (&source, 5)], &raster, &Algorithm::MSSIMSimple),
        Err(PdfError::Refused(errors)) if matches!(errors.as_ref(), [(Subject::Part(0), PdfError::Page { index: 4, count: 2 }), (Subject::Part(1), PdfError::Page { index: 5, count: 2 })])
    );
    Ok(())
}
