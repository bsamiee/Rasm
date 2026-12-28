use core::iter;
use core::panic::Location;

use color::OpaqueColor;
use kurbo::{Affine, Rect};
use pdf_writer::{Name, Pdf, Ref};
use pixel_diff::DiffOptions;
use rasm_pdf::{Document, PdfError};
use rasm_pdf::proofs::Comparison;
use rasm_pdf::proofs::overlay::{Overlay, Registration};
use rasm_pdf::proofs::review::{Alignment, PageMatch, Review};
use rasm_pdf::proofs::text::{Options, Passage};
use rstest::rstest;
use similar::DiffTag;
use strict_num::NormalizedF64;

use crate::errors::Failure;
use crate::fixtures::{raster, raw_pages, raw_pdf};

// --- [FIXTURES] ------------------------------------------------------------------------

fn scanned<const N: usize>(placements: [Option<i32>; N]) -> Result<Document, Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let image = ids.bump();
    let samples = [0, 255, 255, 0, 0, 255];
    pdf.image_xobject(image, &samples).width(3).height(2).bits_per_component(8).color_space().device_gray();
    let streams = placements.map(|position| position.map(|x| format!("q 40 0 0 25 {x} 20 cm /Scan Do Q")));
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [200.0, 100.0], streams.each_ref().map(|stream| stream.as_ref().map_or(&[][..], String::as_bytes)), |_, page| {
        page.resources().x_objects().pair(Name(b"Scan"), image);
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    Ok(Document::new(pdf.finish(), None)?)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn aligns_repeated_blank_and_image_only_pages_through_an_insert_and_delete() -> Result<(), Failure> {
    let before = scanned([Some(5), None, Some(5), Some(90), Some(150)])?;
    let after = scanned([Some(5), Some(55), None, Some(5), Some(150)])?;
    let raster = raster(72.)?;
    let review = Review::new([&before, &after], &[], Alignment::default(), &raster)?;
    assert_eq!(review.pages(), [
        PageMatch::Paired(Registration { pages: [0, 0], .. }),
        PageMatch::Inserted(1),
        PageMatch::Paired(Registration { pages: [1, 2], .. }),
        PageMatch::Paired(Registration { pages: [2, 3], .. }),
        PageMatch::Deleted(3),
        PageMatch::Paired(Registration { pages: [4, 4], .. }),
    ]);
    let visual = review.visual(&raster, &DiffOptions::default())?.collect::<Result<Vec<_>, _>>()?;
    assert_eq!(visual.iter().map(|(row, change)| (*row, change.pixels.diff_pixels)).collect::<Vec<_>>(), [(0, 0), (2, 0), (3, 0), (5, 0)]);
    let overlay = review.overlay(Overlay::Tinted([OpaqueColor::BLACK, OpaqueColor::WHITE]))?;
    assert_eq!(overlay.page_count(), review.pages().len());
    Ok(())
}

#[rstest]
#[case::duplicates([20; 3], [20; 3], Alignment { minimum_similarity: NormalizedF64::ONE, ..Alignment::default() })]
#[case::shifted([5, 75, 145], [6, 76, 146], Alignment::default())]
fn a_moved_blank_does_not_displace_three_scans(
    #[case] previous: [i32; 3],
    #[case] revised: [i32; 3],
    #[case] alignment: Alignment,
) -> Result<(), Failure> {
    let before = scanned([None, Some(previous[0]), Some(previous[1]), Some(previous[2])])?;
    let after = scanned([Some(revised[0]), Some(revised[1]), Some(revised[2]), None])?;
    let review = Review::new([&before, &after], &[], alignment, &raster(72.)?)?;
    assert_eq!(review.pages(), [
        PageMatch::Deleted(0),
        PageMatch::Paired(Registration { pages: [1, 0], .. }),
        PageMatch::Paired(Registration { pages: [2, 1], .. }),
        PageMatch::Paired(Registration { pages: [3, 2], .. }),
        PageMatch::Inserted(3),
    ]);
    Ok(())
}

#[test]
fn a_crossing_anchor_reports_the_conflicting_page_pair() -> Result<(), Failure> {
    let document = scanned([None, None])?;
    let anchors = [[0, 1], [1, 0]].map(|pages| Comparison { registration: Registration { pages, .. }, .. });
    let result = Review::new([&document; 2], &anchors, Alignment::default(), &raster(72.)?);
    assert!(matches!(result, Err(PdfError::AnchorOrder { pages: [1, 0] })));
    Ok(())
}

#[test]
fn a_mask_separates_replaced_cells_on_the_same_line() -> Result<(), Failure> {
    let before = raw_pdf([b"BT /F1 10 Tf 10 60 Td (old) Tj 60 0 Td (hidden) Tj 60 0 Td (red) Tj ET"])?;
    let after = raw_pdf([b"BT /F1 10 Tf 10 60 Td (new) Tj 60 0 Td (hidden) Tj 60 0 Td (blue) Tj ET"])?;
    let anchor = Comparison { registration: Registration { pages: [0; 2], .. }, ignored: &[Rect::new(60., 0., 120., 100.)] };
    let review = Review::new([&before, &after], &[anchor], Alignment::default(), &raster(72.)?)?;
    let changes = review.text(Options::default()).collect::<Vec<_>>();
    let [(row, edit)] = changes.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!((*row, edit.tag), (0, DiffTag::Replace));
    let cells = [&edit.before, &edit.after].map(|side| side.iter().map(Passage::text).collect::<Vec<_>>());
    assert_eq!(cells, [vec![Some("old"), Some("red")], vec![Some("new"), Some("blue")]]);
    Ok(())
}

#[test]
fn a_visual_patch_keeps_the_correct_schedule_when_another_swaps_the_values() -> Result<(), Failure> {
    let before = raw_pdf([b"BT /F1 10 Tf 10 60 Td (Panel A 11 Panel B 77) Tj ET"])?;
    let after = raw_pdf([
        b"BT /F1 10 Tf 10 60 Td (Panel A 77 Panel B 11) Tj ET",
        b"BT /F1 10 Tf 10 60 Td (Panel A 11 Panel B 77) Tj ET 145 30 20 15 re f",
    ])?;
    let review = Review::new([&before, &after], &[], Alignment::default(), &raster(72.)?)?;
    assert_eq!(review.pages(), [PageMatch::Inserted(0), PageMatch::Paired(Registration { pages: [0, 1], .. })]);
    Ok(())
}

#[test]
fn edited_words_and_registered_pixels_return_independent_source_evidence() -> Result<(), Failure> {
    let before = raw_pdf([
        b"BT /F1 10 Tf 18 60 Td (Valve schedule) Tj ET",
        b"BT /F1 10 Tf 18 25 Td (Pressure needs final review) Tj 53 35 Td (mask before) Tj ET 0 0 0 rg 100 20 20 20 re f",
    ])?;
    let after = raw_pdf([
        b"BT /F1 10 Tf 18 60 Td (Valve schedule) Tj ET",
        b"BT /F1 10 Tf 18 25 Td (Pressure needs second review) Tj 63 35 Td (mask after) Tj ET 0 0 0 rg 110 20 20 20 re f",
    ])?;
    let raster = raster(72.)?;
    let registration = Registration { pages: [1, 1], transforms: [Affine::IDENTITY, Affine::translate((-10.0, 0.0))], area: Some(Rect::new(65., 35., 150., 90.)) };
    let anchors = [Comparison { registration, ignored: &[Rect::new(65., 35., 150., 60.)] }];
    let review = Review::new([&before, &after], &anchors, Alignment::default(), &raster)?;
    assert_eq!(review.pages(), [PageMatch::Paired(Registration { pages: [0, 0], .. }), PageMatch::Paired(registration)]);
    let changes = review.text(Options::default()).collect::<Vec<_>>();
    let [(row, edit)] = changes.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!((*row, edit.tag), (1, DiffTag::Replace));
    let words = [&edit.before, &edit.after].map(|side| side.iter().map(|passage| (passage.page.index, passage.text())).collect::<Vec<_>>());
    assert_eq!(words, [vec![(1, Some("final"))], vec![(1, Some("second"))]]);
    assert!(iter::chain(&edit.before, &edit.after).all(|passage| passage.regions().next().is_some()));

    let visual = review.visual(&raster, &DiffOptions::default())?.collect::<Result<Vec<_>, _>>()?;
    let [_, (visual_row, paired)] = visual.as_array::<2>().ok_or(Location::caller())?;
    assert_eq!((*visual_row, paired.registration), (1, registration));
    assert!(paired.pixels.diff_pixels > 0);
    assert_eq!(paired.pixels.ignored_pixels, 85 * 25);
    Ok(())
}

#[test]
fn an_edited_native_text_page_aligns_between_stable_neighbors() -> Result<(), Failure> {
    let before = raw_pdf([
        b"BT /F1 12 Tf 10 60 Td (Drawing register) Tj ET",
        b"BT /F1 12 Tf 10 60 Td (Valve seal orientation A) Tj ET",
        b"BT /F1 12 Tf 10 60 Td (Quality acceptance) Tj ET",
    ])?;
    let after = raw_pdf([
        b"BT /F1 12 Tf 10 60 Td (Drawing register) Tj ET",
        b"BT /F1 12 Tf 10 60 Td (Training contacts) Tj ET",
        b"BT /F1 12 Tf 10 60 Td (Valve seal orientation B) Tj ET",
        b"BT /F1 12 Tf 10 60 Td (Quality acceptance) Tj ET",
    ])?;
    let raster = raster(72.)?;
    let review = Review::new([&before, &after], &[], Alignment::default(), &raster)?;
    assert_eq!(review.pages(), [
        PageMatch::Paired(Registration { pages: [0, 0], .. }),
        PageMatch::Inserted(1),
        PageMatch::Paired(Registration { pages: [1, 2], .. }),
        PageMatch::Paired(Registration { pages: [2, 3], .. }),
    ]);
    Ok(())
}

#[test]
fn repeated_headings_do_not_align_text_across_review_rows() -> Result<(), Failure> {
    let stable = b"BT /F1 12 Tf 10 60 Td (Maintenance notes amber) Tj ET";
    let before = raw_pdf([stable, b"BT /F1 12 Tf 10 60 Td (Maintenance notes bronze) Tj ET"])?;
    let after = raw_pdf([stable, b"BT /F1 12 Tf 10 60 Td (Maintenance notes bronze) Tj ET", b"BT /F1 12 Tf 10 60 Td (Maintenance notes chrome) Tj ET"])?;
    let anchor = Comparison { registration: Registration { pages: [1, 2], .. }, .. };
    let raster = raster(72.)?;
    let review = Review::new([&before, &after], &[anchor], Alignment::default(), &raster)?;
    let changes = review.text(Options::default()).collect::<Vec<_>>();
    let [(inserted_row, inserted), (paired_row, paired)] = changes.as_array::<2>().ok_or(Location::caller())?;
    assert_eq!((*inserted_row, inserted.tag, *paired_row, paired.tag), (1, DiffTag::Insert, 2, DiffTag::Replace));
    let [added, replaced_before, replaced_after] = [&inserted.after, &paired.before, &paired.after].try_map(|passages| {
        let [passage] = passages.as_array::<1>().ok_or(Location::caller())?;
        passage.text().ok_or(Location::caller())
    })?;
    assert_eq!([added, replaced_before, replaced_after], ["Maintenance notes bronze", "bronze", "chrome"]);
    Ok(())
}

#[test]
fn a_shifted_scan_pairs_by_appearance_after_a_different_scan_is_inserted() -> Result<(), Failure> {
    let before = scanned([Some(5), Some(150)])?;
    let after = scanned([Some(75), Some(8), Some(150)])?;
    let raster = raster(72.)?;
    let review = Review::new([&before, &after], &[], Alignment::default(), &raster)?;
    assert_eq!(review.pages(), [
        PageMatch::Inserted(0),
        PageMatch::Paired(Registration { pages: [0, 1], .. }),
        PageMatch::Paired(Registration { pages: [1, 2], .. }),
    ]);
    let visual = review.visual(&raster, &DiffOptions { threshold: 0., cluster_distance: Some(1), ..Default::default() })?.collect::<Result<Vec<_>, _>>()?;
    let [(row, shifted), (_, same)] = visual.as_array::<2>().ok_or(Location::caller())?;
    assert_eq!((*row, same.pixels.diff_pixels), (1, 0));
    assert!(shifted.pixels.diff_pixels > 0);
    assert!(shifted.page_regions().next().is_some());
    Ok(())
}
