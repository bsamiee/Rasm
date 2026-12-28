use core::num::NonZero;
use core::sync::atomic::{AtomicUsize, Ordering};
use core::{assert_matches, iter};
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use color::{AlphaColor, OpaqueColor, Srgb};
use hayro_interpret::{InterpreterSettings, InterpreterWarning};
use image::RgbaImage;
use image::metadata::{Cicp, CicpColorPrimaries};
use kurbo::{Affine, Point, Rect, Vec2};
use moxcms::{ColorProfile, Layout, RenderingIntent, TransformOptions};
use pdf_writer::{Name, Pdf, Ref};
use pixel_diff::{DiffOptions, PixelRect};
use rasm_pdf::proofs::overlay::{Overlay, Registration, overlay};
use rasm_pdf::proofs::{Appearance, Comparison, Raster, Renderer, Simulation, SvgRenderer, difference_tiles, differences};
use rasm_pdf::{Document, PdfError, Subject};
use rstest::rstest;

use crate::errors::Failure;
use crate::fixtures::{cmyk_intent, raster, raw_pages, raw_pdf};

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::exact_divisor(20)]
#[case::partial_edges(32)]
fn render_tiles_match_whole_page_including_boundary_pixels(#[case] tile: u16) -> Result<(), Failure> {
    let doc = raw_pdf([b"0 1 0 rg 20 20 160 60 re f 1 0 1 rg 40 40 20 20 re f"])?;
    let options = raster(72.0)?;
    let whole = Renderer::new(&doc, &options)?.render(0, None)?.image;
    let tiled = Renderer::new(&doc, &Raster { tile: NonZero::new(tile).ok_or(core::panic::Location::caller())?, ..options })?.render(0, None)?.image;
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
    let options = Raster { appearance: Appearance { background: bg, .. }, ..raster(144.0)? };
    let mut renderer = Renderer::new(&doc, &options)?;
    let screen = renderer.render(0, Some(Rect::new(0.0, 0.0, 200.0, 100.0)))?;
    assert_eq!(screen.pixels_to_page * Point::ORIGIN, Point::ORIGIN);
    assert_eq!(screen.pixels_to_page * Point::new(400.0, 200.0), Point::new(200.0, 100.0));
    assert_eq!(screen.image.dimensions(), (400, 200));
    assert_eq!(screen.image.get_pixel(2, 2).0, [0, 0, 255, 255]);
    assert_eq!(screen.image.get_pixel(80, 60).0, [0, 255, 0, 255]);
    assert_matches!(renderer.render(3, None), Err(PdfError::Page { index: 3, count: 1 }));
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
    let press = Renderer::new(&doc, &Raster {
        appearance: Appearance { simulation: Some(Simulation { profile: intent.profile, rendering: RenderingIntent::RelativeColorimetric, .. }), .. },
        ..raster(72.0)?
    })?
    .render(0, None)?
    .image;
    assert_eq!(press.dimensions(), (200, 100));
    assert_eq!([press.get_pixel(5, 5).0, press.get_pixel(40, 50).0, press.get_pixel(140, 50).0].as_flattened(), &expected);
    assert_ne!(expected, samples);
    Ok(())
}

#[rstest]
#[case::custom_display(false)]
#[case::press_simulation(true)]
fn profiled_output_converts_embedded_icc_colors_and_preserves_coverage(#[case] simulate: bool) -> Result<(), Failure> {
    let mut writer = Pdf::new();
    let mut ids = Ref::new(1);
    let icc = ids.bump();
    let graphics = ids.bump();
    writer.icc_profile(icc, &ColorProfile::new_adobe_rgb().encode()?).n(3);
    writer.ext_graphics(graphics).non_stroking_alpha(0.5);
    let (tree, _) = raw_pages(&mut writer, &mut ids, [200.0, 100.0], [b"/Ink cs .4 .7 .2 sc 10 30 50 40 re f .4 .7 .2 rg 70 30 50 40 re f /Half gs 0 1 0 rg 130 30 50 40 re f"], |_, page| {
        let mut resources = page.resources();
        resources.color_spaces().insert(Name(b"Ink")).start::<pdf_writer::writers::ColorSpace<'_>>().icc_based(icc);
        resources.ext_g_states().pair(Name(b"Half"), graphics);
    })?;
    writer.catalog(ids.bump()).pages(tree);
    let document = Document::new(writer.finish(), None)?;
    let background = AlphaColor::TRANSPARENT;
    let baseline = Raster { appearance: Appearance { background, .. }, ..raster(72.0)? };
    let screen = Renderer::new(&document, &baseline)?.render(0, None)?;
    let mut samples = [30, 90, 150].map(|x| screen.image.get_pixel(x, 50).0);
    assert_ne!(samples[0], samples[1]);
    assert!(samples[2][3].abs_diff(128) <= 1);
    let source = ColorProfile::new_srgb();
    let display = Arc::new(ColorProfile::new_display_p3());
    let rendering = RenderingIntent::Perceptual;
    let viewing = RenderingIntent::AbsoluteColorimetric;
    let simulation = simulate.then(|| cmyk_intent().map(|intent| Simulation { profile: intent.profile, rendering, viewing })).transpose()?;
    let mut expected = [[0; 4]; 3];
    let options = |rendering_intent| TransformOptions { rendering_intent, ..TransformOptions::default() };
    match &simulation {
        Some(press) => {
            let mut device = [[0; 4]; 3];
            source.create_transform_8bit(Layout::Rgba, &press.profile, Layout::Rgba, options(rendering))?.transform(samples.as_flattened(), device.as_flattened_mut())?;
            press.profile.create_transform_8bit(Layout::Rgba, &display, Layout::Rgba, options(viewing))?.transform(device.as_flattened(), expected.as_flattened_mut())?;
        }
        None => source.create_transform_8bit(Layout::Rgba, &display, Layout::Rgba, options(RenderingIntent::RelativeColorimetric))?.transform(samples.as_flattened(), expected.as_flattened_mut())?,
    }
    iter::zip(&mut samples, expected).for_each(|(sample, target)| sample[..3].copy_from_slice(&target[..3]));
    let profiled_settings = Raster { appearance: Appearance { background, display: Some(display), simulation }, ..baseline };
    let profiled = Renderer::new(&document, &profiled_settings)?.render(0, None)?;
    assert_eq!(profiled.image.color_space().primaries, CicpColorPrimaries::Unspecified);
    assert_eq!([30, 90, 150].map(|x| profiled.image.get_pixel(x, 50).0), samples);
    assert_eq!(profiled.image.get_pixel(5, 5).0, [0; 4]);
    Ok(())
}

#[test]
fn render_into_reuses_storage_and_fits_thumbnails_in_physical_coordinates() -> Result<(), Failure> {
    let document = raw_pdf([b"1 0 0 rg 0 0 200 100 re f", b"0 0 1 rg 0 0 200 100 re f"])?;
    let mut renderer = Renderer::new(&document, &raster(144.0)?)?;
    let mut image = RgbaImage::default();
    let edge = const { NonZero::new(37).unwrap() };
    let first = renderer.render_fit_into(0, edge, &mut image)?;
    let buffer = image.as_raw().as_ptr();
    assert_eq!(image.dimensions(), (37, 19));
    assert_abs_diff_eq!((first * Point::new(37.0, 0.0)).x, 200.0);
    assert_eq!(image.get_pixel(20, 10).0, [255, 0, 0, 255]);
    let second = renderer.render_fit_into(1, edge, &mut image)?;
    assert_eq!((second, image.as_raw().as_ptr()), (first, buffer));
    assert_eq!(image.color_space(), Cicp::SRGB);
    assert_eq!(image.get_pixel(20, 10).0, [0, 0, 255, 255]);
    let native = renderer.render_into(1, Some(Rect::new(15.0, 10.0, 25.0, 15.0)), &mut image)?;
    assert_eq!(native * Point::new(20.0, 10.0), Point::new(25.0, 15.0));
    assert_eq!(image.dimensions(), (20, 10));
    assert_eq!(image.as_raw().as_ptr(), buffer);
    Ok(())
}

#[test]
fn tiles_locate_every_sample_in_fractional_rotated_crop() -> Result<(), Failure> {
    let mut writer = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut writer, &mut ids, [200.0, 100.0], [b"0.8 0.2 0.1 rg 30 30 100 20 re f"], |_, page| {
        page.crop_box(pdf_writer::Rect::new(25.0, 12.0, 160.0, 80.0)).rotate(90).user_unit(2.0);
    })?;
    writer.catalog(ids.bump()).pages(tree);
    let document = Document::new(writer.finish(), None)?;
    let tile = const { NonZero::new(37).unwrap() };
    let options = Raster { tile, ..raster(144.0)? };
    let mut renderer = Renderer::new(&document, &options)?;
    let area = Some(Rect::new(5.3, 8.9, 91.1, 60.4));
    let whole = renderer.render(0, area)?;
    let origin = whole.pixels_to_page * Point::ORIGIN;
    assert_eq!(origin, Point::new(5.0, 8.5));
    assert_eq!(whole.image.dimensions(), (173, 104));
    let tiles = renderer.tiles(0, area)?.collect::<Result<Vec<_>, _>>()?;
    let panned = renderer.tiles(0, Some(Rect::new(6.0, 9.5, 92.0, 61.0)))?.collect::<Result<Vec<_>, _>>()?;
    assert_eq!(tiles.len(), 20);
    assert_eq!(tiles.iter().map(|sample| (&sample.image, sample.pixels_to_page)).collect::<Vec<_>>(), panned.iter().map(|sample| (&sample.image, sample.pixels_to_page)).collect::<Vec<_>>());
    assert_eq!(tiles[0].pixels_to_page * Point::ORIGIN, Point::ORIGIN);
    iter::zip(&tiles, (0..4).flat_map(|row| (0..5).map(move |column| [column, row]))).for_each(|(raster, grid)| {
        let [left, top] = grid.map(|cell| cell * u32::from(tile.get()));
        assert_eq!(raster.pixels_to_page * Point::ORIGIN, Point::new(f64::from(left) / 2.0, f64::from(top) / 2.0));
        raster.image.enumerate_pixels().for_each(|(x, y, sample)| {
            let expected = (x + left).checked_sub(10).zip((y + top).checked_sub(17)).and_then(|(x, y)| whole.image.get_pixel_checked(x, y));
            assert!(expected.is_none_or(|expected| sample == expected));
        });
    });

    let background = AlphaColor::<Srgb>::new([0.0, 1.0, 0.0, 0.25]);
    let markup = SvgRenderer::new(&document, InterpreterSettings::default()).render(0, background)?;
    let svg = roxmltree::Document::parse(&markup)?;
    let root = svg.root_element();
    assert_eq!(root.attribute("viewBox"), Some("0 0 68 135"));
    assert_eq!(root.attribute("width"), Some("136pt"));
    assert_eq!(root.attribute("height"), Some("270pt"));
    let backdrop = root.first_element_child().ok_or(core::panic::Location::caller())?;
    assert_eq!(backdrop.tag_name().namespace(), root.tag_name().namespace());
    assert_eq!((backdrop.tag_name().name(), backdrop.attribute("width"), backdrop.attribute("height")), ("rect", Some("100%"), Some("100%")));
    assert_eq!((backdrop.attribute("fill"), backdrop.attribute("fill-opacity")), (Some("#00ff00"), Some("0.25")));
    Ok(())
}

#[test]
fn adjacent_viewport_tiles_replay_one_interpretation() -> Result<(), Failure> {
    let mut writer = Pdf::new();
    let mut ids = Ref::new(1);
    let note = ids.bump();
    writer.annotation(note).subtype(pdf_writer::types::AnnotationType::Text).rect(pdf_writer::Rect::new(4.0, 10.0, 7.0, 15.0)).appearance();
    let (tree, _) = raw_pages(&mut writer, &mut ids, [200.0, 100.0], [b".1 .3 .9 rg 12 41 m 30 68 41 65 90 36 c 90 20 l 10 20 l h f"], |_, page| {
        page.annotations([note]);
    })?;
    writer.catalog(ids.bump()).pages(tree);
    let document = Document::new(writer.finish(), None)?;
    let options = Raster { appearance: Appearance { background: AlphaColor::TRANSPARENT, .. }, ..raster(72.0)? };
    let whole = Renderer::new(&document, &options)?.render(0, None)?;
    let interpretations = Arc::new(AtomicUsize::default());
    let warning_sink = {
        let interpretations = interpretations.clone();
        Arc::new(move |warning| {
            matches!(warning, InterpreterWarning::UnresolvedAnnotationAppearance).then(|| interpretations.fetch_add(1, Ordering::Relaxed));
        })
    };
    let interpreter = InterpreterSettings { warning_sink, ..InterpreterSettings::default() };
    let config = Raster { tile: const { NonZero::new(40).unwrap() }, interpreter: Some(interpreter), ..options };
    let mut renderer = Renderer::new(&document, &config)?;
    let tiles = renderer.tiles(0, Some(Rect::new(0.0, 40.0, 80.0, 80.0)))?.collect::<Result<Vec<_>, _>>()?;
    assert_eq!(tiles.len(), 2);
    let shifted = renderer.tiles(0, Some(Rect::new(40.0, 40.0, 80.0, 80.0)))?.next().ok_or(core::panic::Location::caller())??;
    assert_eq!((&shifted.image, shifted.pixels_to_page), (&tiles[1].image, tiles[1].pixels_to_page));
    assert_eq!(interpretations.load(Ordering::Relaxed), 1);
    iter::zip(&tiles, [0, 40]).for_each(|(tile, left)| {
        let mismatch = tile.image.enumerate_pixels().find_map(|(x, y, pixel)| (pixel != whole.image.get_pixel(x + left, y + 40)).then_some((x, y)));
        assert_eq!(mismatch, None);
    });
    Ok(())
}

#[test]
fn enormous_pages_can_be_sampled_without_allocating_the_sheet() -> Result<(), Failure> {
    let mut writer = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut writer, &mut ids, [200.0, 100.0], [b""], |_, page| {
        page.user_unit(1000.0);
    })?;
    writer.catalog(ids.bump()).pages(tree);
    let document = Document::new(writer.finish(), None)?;
    let options = Raster { tile: const { NonZero::new(64).unwrap() }, ..raster(72.0)? };
    let mut renderer = Renderer::new(&document, &options)?;
    let tile = renderer.tiles(0, None)?.next().ok_or(core::panic::Location::caller())??;
    assert_eq!(tile.image.dimensions(), (64, 64));
    assert_eq!(tile.pixels_to_page * Point::new(64.0, 64.0), Point::new(64.0, 64.0));
    let comparison = Comparison { registration: Registration { pages: [0; 2], .. }, .. };
    let diff = DiffOptions { emit_diff_image: true, ..DiffOptions::default() };
    let (_, first) = difference_tiles([&document; 2], [comparison], &options, &diff)?.next().ok_or(core::panic::Location::caller())??;
    assert_eq!(first.page_bounds, [Rect::new(0.0, 0.0, 200_000.0, 100_000.0); 2]);
    assert_eq!(first.pixels.total_pixels, 64 * 64);
    assert_eq!(first.pixels.diff_pixels, 0);
    Ok(())
}

#[test]
fn masked_differences_map_changed_pixels_from_unequal_sheets_to_points() -> Result<(), Failure> {
    let before = raw_pdf([b""])?;
    let mut writer = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut writer, &mut ids, [250.0, 100.0], [b"0 g 210 50 10 10 re f 230 50 10 10 re f"], |_, _| {})?;
    writer.catalog(ids.bump()).pages(tree);
    let after = Document::new(writer.finish(), None)?;
    let raster = raster(144.0)?;
    let diff = DiffOptions { threshold: 0.0, cluster_distance: Some(1), emit_diff_image: true, ..DiffOptions::default() };
    let comparison = Comparison {
        registration: Registration { pages: [0; 2], area: Some(Rect::new(200.0, 35.0, 249.0, 55.0)), transforms: [Affine::IDENTITY, Affine::translate(Vec2::new(-3.0, -2.0))] },
        ignored: &[Rect::new(207.0, 38.0, 217.0, 48.0)],
    };
    let mut results = differences([&before, &after], [comparison, Comparison { registration: Registration { pages: [1, 2], ..comparison.registration }, ..comparison }], &raster, &diff)?;
    let result = results.next().ok_or(core::panic::Location::caller())??;
    assert_eq!(result.page_bounds, [Rect::new(0.0, 0.0, 200.0, 100.0), Rect::new(-3.0, -2.0, 247.0, 98.0)]);
    assert_eq!(result.pixels_to_comparison * Point::ORIGIN, Point::new(200.0, 35.0));
    assert_eq!(result.pixels.ignored_pixels, 400);
    assert_eq!(result.pixels.diff_pixels, 400);
    assert_eq!(result.regions().collect::<Vec<_>>(), [Rect::new(227.0, 38.0, 237.0, 48.0)]);
    assert_eq!(result.page_regions().next().map(|pages| pages.map(|corners| corners[0])), Some([Point::new(227.0, 38.0), Point::new(230.0, 40.0)]));
    assert_matches!(result.pixels.diff_image, Some(_));
    assert_matches!(results.next(), Some(Err(PdfError::Refused(errors))) if errors.len().get() == 2);
    Ok(())
}

#[test]
fn overlay_tints_raster_ink_while_leaving_white_samples_unpainted() -> Result<(), Failure> {
    let mut writer = Pdf::new();
    let mut ids = Ref::new(1);
    let image = ids.bump();
    let samples = [[0, 0, 0], [128, 128, 128], [255; 3], [0, 255, 0]];
    writer.image_xobject(image, samples.as_flattened()).width(4).height(1).bits_per_component(8).color_space().device_rgb();
    let (tree, _) = raw_pages(&mut writer, &mut ids, [200.0, 100.0], [b"q 80 0 0 20 50 50 cm /Picture Do Q"], |_, page| {
        page.resources().x_objects().pair(Name(b"Picture"), image);
    })?;
    writer.catalog(ids.bump()).pages(tree);
    let before = Document::new(writer.finish(), None)?;
    let after = raw_pdf([b""])?;
    let tinted = overlay([&before, &after], [Registration { pages: [0; 2], .. }], Overlay::Tinted([OpaqueColor::new([1.0, 0.0, 0.0]), OpaqueColor::new([0.0, 0.0, 1.0])]))?;
    let options = Raster { appearance: Appearance { background: AlphaColor::TRANSPARENT, .. }, ..raster(72.0)? };
    let proof = Renderer::new(&tinted, &options)?.render(0, None)?.image;
    assert_eq!(proof.get_pixel(55, 40).0, [255, 0, 0, 255]);
    let gray_tinted = proof.get_pixel(75, 40).0;
    assert_eq!(gray_tinted[..3], [255, 0, 0]);
    assert!(gray_tinted[3].abs_diff(127) <= 2);
    assert_eq!(proof.get_pixel(95, 40).0[3], 0);
    let green_tinted = proof.get_pixel(115, 40).0;
    assert_eq!(green_tinted[..3], [255, 0, 0]);
    assert!((1..gray_tinted[3]).contains(&green_tinted[3]));
    assert_eq!(proof.get_pixel(10, 10).0[3], 0);
    Ok(())
}

#[test]
fn similarity_respects_ignored_pixels_and_locates_failed_page_pairs() -> Result<(), Failure> {
    let source = raw_pdf([b"0 0 0 rg 10 10 40 40 re f", b"0 0 0 rg 50 50 40 40 re f"])?;
    let raster = raster(72.0)?;
    let options = DiffOptions { compute_ssim: true, ..DiffOptions::default() };
    let region = [Rect::new(10.0, 50.0, 50.0, 90.0), Rect::new(50.0, 10.0, 90.0, 50.0)];
    let mut results = differences(
        [&source, &source],
        [
            Comparison { registration: Registration { pages: [0, 0], .. }, .. },
            Comparison { registration: Registration { pages: [0, 1], .. }, .. },
            Comparison { registration: Registration { pages: [0, 1], .. }, ignored: &region },
            Comparison { registration: Registration { pages: [4, 5], .. }, .. },
        ],
        &raster,
        &options,
    )?;
    let same = results.next().ok_or(core::panic::Location::caller())??.pixels;
    let shifted = results.next().ok_or(core::panic::Location::caller())??.pixels;
    let ignored = results.next().ok_or(core::panic::Location::caller())??.pixels;
    assert_abs_diff_eq!(same.ssim.ok_or(core::panic::Location::caller())?, 1.0, epsilon = 1.0e-6);
    assert!(shifted.ssim.is_some_and(|score| score < 0.95));
    assert_abs_diff_eq!(ignored.ssim.ok_or(core::panic::Location::caller())?, 1.0, epsilon = 1.0e-6);
    assert_eq!(ignored.diff_pixels, 0);
    assert_matches!(
        results.next(),
        Some(Err(PdfError::Refused(errors))) if matches!(errors.as_ref(), [(Subject::Part(0), PdfError::Page { index: 4, count: 2 }), (Subject::Part(1), PdfError::Page { index: 5, count: 2 })])
    );
    Ok(())
}

#[test]
fn streamed_comparison_preserves_masked_pixel_counts_and_image_across_tile_edges() -> Result<(), Failure> {
    let before = raw_pdf([b"0 g 53 48 m 99 48 l 53 83 l h f"])?;
    let after = raw_pdf([b"0 g 53.5 48 m 99.5 48 l 53.5 83 l h f 72 30 14 17 re f"])?;
    let raster = Raster { tile: const { NonZero::new(23).unwrap() }, ..raster(72.0)? };
    let options = DiffOptions { threshold: 0.0, emit_diff_image: true, ignore_regions: vec![PixelRect::new(19, 10, 13, 21)], ..DiffOptions::default() };
    let comparison = Comparison { registration: Registration { pages: [0; 2], area: Some(Rect::new(44.5, 13.75, 102.25, 69.5)), .. }, ignored: &[Rect::new(61.0, 31.0, 83.0, 43.0)] };
    let whole = differences([&before, &after], [comparison], &raster, &options)?.next().ok_or(core::panic::Location::caller())??;
    let image = whole.pixels.diff_image.as_ref().ok_or(core::panic::Location::caller())?;
    let tiles = difference_tiles([&before, &after], [comparison], &raster, &options)?.collect::<Result<Vec<_>, _>>()?;
    assert_eq!(tiles.len(), 9);
    assert!(whole.pixels.aa_pixels > 0);
    assert_eq!(tiles.iter().map(|(_, tile)| tile.pixels.total_pixels).sum::<u64>(), whole.pixels.total_pixels);
    assert_eq!(tiles.iter().map(|(_, tile)| tile.pixels.ignored_pixels).sum::<u64>(), whole.pixels.ignored_pixels);
    assert_eq!(tiles.iter().map(|(_, tile)| tile.pixels.aa_pixels).sum::<u64>(), whole.pixels.aa_pixels);
    assert_eq!(tiles.iter().map(|(_, tile)| tile.pixels.diff_pixels).sum::<u64>(), whole.pixels.diff_pixels);
    tiles.into_iter().try_for_each(|(pair, tile)| {
        let [x, y] = tile.pixel_offset;
        let pixels = tile.pixels.diff_image.ok_or(core::panic::Location::caller())?;
        assert_eq!(pair, 0);
        assert_eq!(tile.pixels_to_comparison * Point::ORIGIN, whole.pixels_to_comparison * Point::new(f64::from(x), f64::from(y)));
        let width = pixels.width as usize * 4;
        pixels.data.chunks_exact(width).zip(y..).for_each(|(tile_row, row)| {
            let start = (row as usize * image.width as usize + x as usize) * 4;
            assert_eq!(tile_row, &image.data[start..][..width]);
        });
        Ok::<_, Failure>(())
    })
}

#[test]
fn comparison_stream_reports_local_similarity_and_pulls_pairs_on_demand() -> Result<(), Failure> {
    let before = raw_pdf([b""])?;
    let after = raw_pdf([b"0 g 0 90 10 10 re f 20 90 10 10 re f"])?;
    let raster = Raster { tile: const { NonZero::new(10).unwrap() }, ..raster(72.0)? };
    let options = DiffOptions { compute_ssim: true, ..DiffOptions::default() };
    let comparison = Comparison { registration: Registration { pages: [0; 2], area: Some(Rect::new(0.0, 0.0, 30.0, 10.0)), .. }, ignored: &[Rect::new(0.0, 0.0, 10.0, 10.0)] };
    let pulled = core::cell::Cell::new(0);
    let requests = [comparison, Comparison { registration: Registration { pages: [8, 9], ..comparison.registration }, ..comparison }].into_iter().inspect(|_| pulled.set(pulled.get() + 1));
    let mut stream = difference_tiles([&before, &after], requests, &raster, &options)?;
    assert_eq!(pulled.get(), 0);
    let scores = stream.by_ref().take(3).map(|result| result.map(|(_, tile)| tile.pixels.ssim)).collect::<Result<Vec<_>, _>>()?;
    assert_matches!(scores.as_slice(), [None, Some(1.0), Some(changed)] if *changed < 0.1);
    assert_eq!(pulled.get(), 1);
    assert_matches!(stream.next(), Some(Err(PdfError::Refused(errors))) if errors.len().get() == 2);
    assert_eq!(pulled.get(), 2);
    Ok(())
}
