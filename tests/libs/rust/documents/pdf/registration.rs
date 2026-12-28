use core::num::NonZero;
use core::panic::Location;

use color::palette;
use kurbo::{Affine, Point, Rect, Size};
use pdf_writer::writers::Page;
use pdf_writer::{Pdf, Ref};
use pixel_diff::{DiffOptions, PixelRect};
use rasm_pdf::proofs::overlay::{Overlay, Registration};
use rasm_pdf::proofs::review::{Alignment, PageMatch, Review};
use rasm_pdf::proofs::text::Options;
use rasm_pdf::proofs::{Appearance, Comparison, Raster, Renderer, difference_tiles};
use rasm_pdf::{Document, frame};

use crate::errors::Failure;
use crate::fixtures::{raster, raw_pages, raw_pdf};

// --- [FIXTURES] ------------------------------------------------------------------------

fn sheet(size: [f32; 2], stream: &[u8], mut configure: impl FnMut(&mut Page<'_>)) -> Result<Document, Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, size, [stream], |_, page| configure(page))?;
    pdf.catalog(ids.bump()).pages(tree);
    Ok(Document::new(pdf.finish(), None)?)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn fractional_crop_uses_physical_extent_before_raster_rounding() -> Result<(), Failure> {
    let source = sheet([40.0; 2], b"1 0 0 rg 10 20 0.5 0.25 re f", |page| {
        page.crop_box(pdf_writer::Rect::new(10.0, 20.0, 10.5, 20.25)).rotate(90).user_unit(100.0);
    })?;
    let (map, size) = frame(source.page(0)?);
    assert_eq!(size, Size::new(25.0, 50.0));
    assert_eq!(map.transform_rect_bbox(Rect::new(10.0, 20.0, 10.5, 20.25)), size.to_rect());
    let image = Renderer::new(&source, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!(image.dimensions(), (25, 50));
    assert_eq!(image.get_pixel(12, 25).0, [255, 0, 0, 255]);
    Ok(())
}

#[test]
fn registered_difference_clips_source_crop_and_projects_masks_and_changes_to_each_page() -> Result<(), Failure> {
    let before = sheet([200.0; 2], b"0 g 20 125 20 40 re f", |_| {})?;
    let after = sheet([120.0, 100.0], b"0 g 80 35 10 20 re f 30 40 5 5 re f 4 38 4 4 re f", |page| {
        page.crop_box(pdf_writer::Rect::new(10.0, 20.0, 110.0, 80.0)).rotate(90).user_unit(2.0);
    })?;
    let registration = Registration { pages: [0; 2], transforms: [Affine::IDENTITY, Affine::new([0.0, 1.0, -1.0, 0.0, 180.0, 5.0])], area: Some(Rect::new(13.0, 23.0, 196.0, 96.0)) };
    let anchor = Comparison { registration, ignored: &[Rect::new(130.0, 45.0, 132.0, 55.0)] };
    let options = DiffOptions { threshold: 0.0, cluster_distance: Some(1), ignore_regions: vec![PixelRect::new(236, 44, 6, 20)], ..DiffOptions::default() };
    let raster = raster(144.0)?;
    let review = Review::new([&before, &after], &[anchor], Alignment::default(), &raster)?;
    assert_eq!(review.pages(), [PageMatch::Paired(registration)]);
    let (row, result) = review.visual(&raster, &options)?.next().ok_or(Location::caller())??;
    assert_eq!((row, result.registration), (0, registration));
    assert_eq!(result.page_bounds, [Rect::new(0.0, 0.0, 200.0, 200.0), Rect::new(-20.0, 5.0, 180.0, 125.0)]);
    assert_eq!(result.pixels_to_comparison * Point::ORIGIN, Point::new(13.0, 23.0));
    assert_eq!((result.pixels.ignored_pixels, result.pixels.diff_pixels), (160, 240));
    assert_eq!(result.regions().collect::<Vec<_>>(), [Rect::new(134.0, 45.0, 140.0, 55.0)]);

    let quads = result.page_regions().collect::<Vec<_>>();
    let &[[before_quad, after_quad]] = quads.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(before_quad, [(134.0, 45.0), (140.0, 45.0), (140.0, 55.0), (134.0, 55.0)].map(Point::from));
    assert_eq!(after_quad, [(40.0, 46.0), (40.0, 40.0), (50.0, 40.0), (50.0, 46.0)].map(Point::from));
    let pdf_space = frame(after.page(0)?).0.inverse();
    assert_eq!(after_quad.map(|point| pdf_space * point), [(33.0, 40.0), (30.0, 40.0), (30.0, 45.0), (33.0, 45.0)].map(Point::from));
    Ok(())
}

#[test]
fn revision_alignment_retains_repeated_and_blank_pages_across_insertions_and_removals() -> Result<(), Failure> {
    let introduction = b"0 g 17 20 166 10 re f BT /F1 9 Tf 15 85 Td (Introduction and scope) Tj ET";
    let schedule = b"0 g 75 15 50 60 re f BT /F1 9 Tf 15 85 Td (Panel type and connector schedule) Tj ET";
    let removed = b"1 0 1 rg 20 15 26 82 re f 0 g BT /F1 9 Tf 55 40 Td (Roller blind quantities) Tj ET";
    let inserted = b"0 1 0 rg 153 15 38 70 re f 0 g BT /F1 9 Tf 15 40 Td (Ventilation calculation) Tj ET";
    let version = |load| format!("0 g 15 15 170 45 re S BT /F1 8 Tf 20 85 Td (Deck load at north bay rated {load} kPa) Tj ET");
    let [earlier, revised] = [version(42), version(45)];
    let before = raw_pdf([introduction, schedule, removed, schedule, b"", earlier.as_bytes()])?;
    let after = raw_pdf([introduction, inserted, schedule, schedule, b"", revised.as_bytes()])?;

    let raster = raster(72.0)?;
    let review = Review::new([&before, &after], &[], Alignment::default(), &raster)?;
    let pair = |pages| PageMatch::Paired(Registration { pages, .. });
    assert_eq!(review.pages(), [pair([0, 0]), PageMatch::Inserted(1), pair([1, 2]), PageMatch::Deleted(2), pair([3, 3]), pair([4, 4]), pair([5, 5]),]);

    let edits = review.text(Options::default()).collect::<Vec<_>>();
    let passages = [0, 1].try_map(|side| {
        edits
            .iter()
            .flat_map(|(_, edit)| [&edit.before, &edit.after][side])
            .filter(|passage| !passage.bytes.is_empty())
            .map(|passage| Ok((passage.page.index, passage.text().ok_or(Location::caller())?)))
            .collect::<Result<Vec<_>, Failure>>()
    })?;
    assert_eq!(passages, [vec![(2, "Roller blind quantities"), (5, "42")], vec![(1, "Ventilation calculation"), (5, "45")]]);
    assert!(
        edits.iter().flat_map(|(_, edit)| [&edit.before, &edit.after]).flatten().filter(|passage| passage.page.index == 5 && !passage.bytes.is_empty()).all(|passage| passage.regions().count() == 2)
    );

    let options = DiffOptions { threshold: 0.0, include_aa: true, ..DiffOptions::default() };
    let visual = review.visual(&raster, &options)?.collect::<Result<Vec<_>, _>>()?;
    let ink = visual.iter().filter(|(_, difference)| difference.pixels.diff_pixels > 0).map(|(row, difference)| (*row, difference.registration.pages));
    assert_eq!(ink.collect::<Vec<_>>(), [(6, [5, 5])]);

    let proof = review.overlay(Overlay::Tinted([palette::css::RED.discard_alpha(), palette::css::BLUE.discard_alpha()]))?;
    assert_eq!(proof.page_count(), 7);
    let mut renderer = Renderer::new(&proof, &raster)?;
    assert_eq!(renderer.render(1, None)?.image.get_pixel(170, 30).0, [0, 255, 0, 255]);
    assert_eq!(renderer.render(3, None)?.image.get_pixel(30, 30).0, [255, 0, 255, 255]);
    assert!(renderer.render(5, None)?.image.pixels().all(|pixel| pixel.0 == [255; 4]));
    Ok(())
}

#[test]
fn drawing_correspondence_uses_source_ink_with_a_black_preview_background() -> Result<(), Failure> {
    let left = b"0 g 12 15 24 70 re f";
    let before = raw_pdf([left, b"0 g 76 15 24 70 re f"])?;
    let after = raw_pdf([b"0 g 150 15 24 70 re f", left])?;
    let raster = Raster { appearance: Appearance { background: palette::css::BLACK, .. }, ..raster(72.0)? };
    let review = Review::new([&before, &after], &[], Alignment::default(), &raster)?;
    assert_eq!(review.pages(), [PageMatch::Inserted(0), PageMatch::Paired(Registration { pages: [0, 1], .. }), PageMatch::Deleted(1),]);
    Ok(())
}

#[test]
fn maximum_tile_size_preserves_differences_at_the_far_edge() -> Result<(), Failure> {
    let page = |stream: &[u8]| {
        sheet([13_107.0, 4.0], stream, |page| {
            page.user_unit(5.0);
        })
    };
    let before = page(b"")?;
    let after = page(b"0 g 13104 0 3 4 re f")?;
    let raster = Raster { tile: NonZero::<u16>::MAX, ..raster(72.0)? };
    let options = DiffOptions { threshold: 0.0, ..DiffOptions::default() };
    let comparison = Comparison { registration: Registration { pages: [0; 2], .. }, .. };
    let (total, changed) = difference_tiles([&before, &after], [comparison], &raster, &options)?.try_fold((0, 0), |(total, changed), difference| {
        let (_, difference) = difference?;
        Ok::<_, Failure>((total + difference.pixels.total_pixels, changed + difference.pixels.diff_pixels))
    })?;
    assert_eq!((total, changed), (65_535 * 20, 15 * 20));
    Ok(())
}
