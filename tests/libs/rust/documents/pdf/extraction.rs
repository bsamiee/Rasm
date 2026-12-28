use core::assert_matches;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use kurbo::{Affine, Cap, CubicBez, Join, Line, ParamCurve as _, ParamCurveDeriv as _, Point, Rect, Shape as _, Size};
use pdf_oxide::ocr::{OcrOutput, OcrSpan};
use pdf_writer::{Name, Pdf, Ref};
use rasm_drawing::{Color, Element, PositiveLength};
use rasm_pdf::editing::content::{Addition, compose};
use rasm_pdf::extraction::geometry::{Snap, SnapTarget};
use rasm_pdf::extraction::ocr::{Recognition, recognize, searchable};
use rasm_pdf::extraction::{extract, page_results, paths};
use rasm_pdf::measurement::rectilinear::{Calibration, calibrate, locate, measures};
use rasm_pdf::placement::Placement;
use rasm_pdf::proofs::Renderer;
use rasm_pdf::{Document, PdfError, Subject};
use rstest::rstest;
use typed_floats::tf64::PositiveFinite;
use uom::si::f64::Length;
use uom::si::length::{Units, meter};

use crate::errors::Failure;
use crate::fixtures::{RAW_SIZE, TOLERANCE, optional_content, raster, raw_pages, raw_pdf};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [OCR]

#[test]
fn recognizes_pixels_with_the_cropped_raster_transform() -> Result<(), Failure> {
    let document = raw_pdf([b""])?;
    let raster = raster(144.0)?;
    let image = Renderer::new(&document, &raster)?.render(0, Some(Rect::new(5.25, 8.25, 30.0, 20.0)))?;
    let recognized = recognize(image, |image| {
        assert_eq!((image.width(), image.height()), (50, 24));
        Ok::<_, PdfError>(recognition("scan", [2.0, 4.0, 18.0, 16.0]).output)
    })?;
    assert_eq!(recognized.output.spans[0].text, "scan");
    assert_eq!(recognized.pixels_to_page * Point::new(2.0, 4.0), Point::new(6.0, 10.0));
    Ok(())
}

#[test]
fn grafts_only_missing_unicode_text_and_preserves_visible_content() -> Result<(), Failure> {
    let document = raw_pdf([b"1 0 0 rg 65 20 100 30 re f BT /F1 12 Tf 10 60 Td (native) Tj ET 1 0 0 1 50 0 cm"])?;
    let raster = raster(72.0)?;
    let retained = recognition("native", [10.0, 27.0, 42.0, 41.0]);
    let scan = recognition("Système 𐍈", [68.0, 54.0, 135.0, 78.0]);
    let (edited, written) = searchable(&document, [(0, &retained), (0, &scan), (0, &scan)])?;
    assert_eq!(written.get(&0), Some(&1));
    assert!(edited.bytes().starts_with(document.bytes()));
    assert_eq!(Renderer::new(&edited, &raster)?.render(0, None)?.image, Renderer::new(&document, &raster)?.render(0, None)?.image);
    let extracted = extract(&edited, [0], pdf_oxide::PdfDocument::extract_text)?;
    let [text] = extracted.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(text.matches("native").count(), 1);
    assert!(text.contains("Système 𐍈"), "{text:?}");
    let (again, written) = searchable(&edited, [(0, &scan)])?;
    assert_eq!(written, Default::default());
    assert_eq!(again.bytes(), edited.bytes());
    Ok(())
}

#[test]
fn graft_keeps_the_uncovered_suffix_of_a_partly_native_line() -> Result<(), Failure> {
    let document = raw_pdf([b"BT /F1 12 Tf 20 60 Td (native) Tj ET"])?;
    let scan = recognition("native text", [20.0, 26.0, 96.0, 42.0]);
    let (edited, written) = searchable(&document, [(0, &scan)])?;
    assert_eq!(written.get(&0), Some(&1));
    let extracted = extract(&edited, [0], pdf_oxide::PdfDocument::extract_text)?;
    let [text] = extracted.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(text.matches("native").count(), 1);
    assert_eq!(text.matches("text").count(), 1);
    Ok(())
}

#[test]
fn graft_preserves_mixed_direction_text_in_logical_order() -> Result<(), Failure> {
    let document = raw_pdf([b""])?;
    let line = "פרק Alpha 42";
    let scan = recognition(line, [32.0, 39.0, 150.0, 54.0]);
    let (edited, written) = searchable(&document, [(0, scan)])?;
    assert_eq!(written.get(&0), Some(&1));
    let extracted = extract(&edited, [0], pdf_oxide::PdfDocument::extract_text)?;
    let [text] = extracted.as_array::<1>().ok_or(Location::caller())?;
    assert!(text.contains(line), "{text:?}");
    Ok(())
}

#[test]
fn graft_keeps_unicode_mappings_across_multiple_font_subsets() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [1500.0, 140.0], [b""], |_, _| {})?;
    pdf.catalog(ids.bump()).pages(tree);
    let document = Document::new(pdf.finish(), None)?;
    let characters = ('\u{4e00}'..='\u{4f08}').collect::<String>();
    let scan = recognition(&characters, [30.0, 30.0, 1400.0, 46.0]);
    let (edited, written) = searchable(&document, [(0, scan)])?;
    assert_eq!(written.get(&0), Some(&1));
    let extracted = extract(&edited, [0], pdf_oxide::PdfDocument::extract_text)?;
    let [text] = extracted.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(text.split_whitespace().collect::<String>(), characters);
    Ok(())
}

#[test]
fn graft_uses_display_space_on_a_rotated_crop_with_user_units() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b"0 0 1 rg 24 15 80 54 re f"], |_, page| {
        page.crop_box(pdf_writer::Rect::new(20.0, 10.0, 160.0, 90.0)).rotate(90).pair(Name(b"UserUnit"), 2.0);
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    let document = Document::new(pdf.finish(), None)?;
    let scan = recognition("rotation", [10.0, 20.0, 70.0, 35.0]);
    let (edited, written) = searchable(&document, [(0, &scan)])?;
    assert_eq!(written.get(&0), Some(&1));
    let raster = raster(96.0)?;
    assert_eq!(Renderer::new(&edited, &raster)?.render(0, None)?.image, Renderer::new(&document, &raster)?.render(0, None)?.image);
    let (again, repeated) = searchable(&edited, [(0, &scan)])?;
    assert!(repeated.is_empty());
    assert_eq!(again.bytes(), edited.bytes());
    Ok(())
}

#[test]
fn graft_remains_searchable_after_adding_foreground_artwork() -> Result<(), Failure> {
    let source = raw_pdf([b"1 0 0 1 80 0 cm"])?;
    let scan = recognition("Searchable", [16.0, 20.0, 60.0, 32.0]);
    let artwork = raw_pdf([b"0 0 1 rg 0 0 40 100 re f"])?;
    let addition = Addition { artwork: Placement { source: (&artwork, 0), .. }, .. };
    let (recognized, written) = searchable(&source, [(0, &scan)])?;
    let result = compose(&recognized, [(0, addition)])?;
    let (again, repeated) = searchable(&result, [(0, &scan)])?;
    assert_eq!(written.get(&0), Some(&1));
    assert!(repeated.is_empty());
    assert_eq!(again.bytes(), result.bytes());
    let extracted = extract(&result, [0], pdf_oxide::PdfDocument::extract_text)?;
    assert_eq!(extracted.first().map(|text| text.trim()), Some("Searchable"));
    let image = Renderer::new(&result, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!([20, 90].map(|x| image.get_pixel(x, 10).0), [[0, 0, 255, 255], [255, 255, 255, 255]]);
    Ok(())
}

fn recognition(text: &str, [left, top, right, bottom]: [f32; 4]) -> Recognition {
    Recognition {
        output: OcrOutput {
            spans: vec![OcrSpan { text: text.to_owned(), polygon: [[left, top], [right, top], [right, bottom], [left, bottom]], confidence: 1.0, char_confidences: Vec::new() }],
            total_confidence: 1.0,
        },
        pixels_to_page: Affine::IDENTITY,
    }
}

// --- [PAGE_SELECTION]

#[test]
fn extract_reads_requested_text_in_request_order_with_duplicates() -> Result<(), Failure> {
    let doc = raw_pdf([b"BT /F1 12 Tf 20 60 Td (first) Tj ET", b"BT /F1 12 Tf 20 60 Td (second) Tj ET"])?;
    assert_eq!(extract(&doc, [1, 0, 1], |engine, index| engine.extract_text(index).map(|text| text.trim().to_owned()))?, ["second", "first", "second"]);
    assert_eq!(extract(&doc, [], pdf_oxide::PdfDocument::extract_text)?, Vec::<String>::new());
    Ok(())
}

#[test]
fn extract_accumulates_page_refusals_without_calling_reader_on_invalid_indices() -> Result<(), Failure> {
    let doc = raw_pdf([b"", b""])?;
    let mut visited = Vec::new();
    let refused = extract(&doc, [5, 1, 9, 0], |_, index| {
        visited.push(index);
        Ok::<_, PdfError>(index)
    });
    assert_eq!(visited, [1, 0]);
    assert_matches!(
        refused,
        Err(PdfError::Refused(errors)) if matches!(
            errors.as_ref(),
            [(Subject::Page(5), PdfError::Page { index: 5, count: 2 }), (Subject::Page(9), PdfError::Page { index: 9, count: 2 })]
        )
    );
    Ok(())
}

#[test]
fn extract_attributes_reader_errors_to_original_page_indices() -> Result<(), Failure> {
    let doc = raw_pdf([b"", b""])?;
    let requested = [1, 0, 1];
    let refused = extract(&doc, requested, |_, index| Err::<(), _>(PdfError::Numbering(index)));
    assert_matches!(
        refused,
        Err(PdfError::Refused(errors)) if matches!(errors.as_ref(), [
            (Subject::Page(1), PdfError::Numbering(1)),
            (Subject::Page(0), PdfError::Numbering(0)),
            (Subject::Page(1), PdfError::Numbering(1))
        ])
    );
    let individual = page_results(&doc, requested, |_, index, _| Err::<(), _>(PdfError::Numbering(index)))?.map(|result| result.map_err(|error| (error.index, error.source))).collect::<Vec<_>>();
    assert_matches!(individual.as_slice(), [Err((1, PdfError::Numbering(1))), Err((0, PdfError::Numbering(0))), Err((1, PdfError::Numbering(1)))]);
    Ok(())
}

// --- [GEOMETRY]

#[test]
fn paths_retains_fill_rules_and_scaled_stroke_styles() -> Result<(), Failure> {
    let document = raw_pdf([b"10 10 70 70 re 20 20 30 30 re f* q 2 0 0 3 0 0 cm 5 M [3 6 2] 4 d 1 w 0 7 m 25 7 l S Q"])?;
    let extracted = paths(&document, [0], None, TOLERANCE)?;
    let [page] = extracted.as_array::<1>().ok_or(Location::caller())?;
    let [filled, stroked] = page.marks.as_array::<2>().ok_or(Location::caller())?;
    let region = filled.ink()?;
    assert_abs_diff_eq!(region.area().abs(), 4000.0, epsilon = 1.0e-6);
    assert_eq!(region.winding(Point::new(30.0, 62.0)), 0);
    let style = match &stroked.mode {
        hayro_interpret::DrawMode::Stroke(style) => Ok(style),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
    assert_eq!((style.line_width, style.miter_limit, style.dash_offset), (1.0, 5.0, 4.0));
    assert_eq!(style.dash_array.as_slice(), [3.0, 6.0, 2.0]);
    assert_eq!(stroked.properties.transform.as_coeffs(), [2.0, 0.0, 0.0, -3.0, 0.0, 100.0]);
    assert_matches!(page.elements()?.as_slice(), [Element::Fill { .. }, Element::Fill { .. }]);
    Ok(())
}

#[test]
fn paths_decodes_geometry_color_width_cap_and_join_from_pdf_operators() -> Result<(), Failure> {
    let doc = raw_pdf([b"1 0 0 rg 10 60 30 30 re f 0 0 1 RG 3 w 1 J 2 j 120 80 m 180 20 l S"])?;
    let extracted = paths(&doc, [0], None, TOLERANCE)?;
    let [page] = extracted.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(page.size, Size::new(200.0, 100.0));
    assert_eq!(page.marks.iter().map(|mark| mark.layer).collect::<Vec<_>>(), [None, None]);
    let elements = page.elements()?;
    let (region, fill, path, pen) = match &elements {
        [Element::Fill { region, color: Color::Srgb(fill), .. }, Element::Stroke { path, pen, .. }] => Ok((region, fill, path, pen)),
        _ => Err(Failure::Missing(Location::caller())),
    }?;
    assert_eq!(region.bounding_box(), Rect::new(10.0, 10.0, 40.0, 40.0));
    assert_abs_diff_eq!(region.area().abs(), 900.0, epsilon = 1.0e-6);
    assert_eq!(fill.components, [1.0, 0.0, 0.0]);
    assert_eq!(path.elements(), [kurbo::PathEl::MoveTo(Point::new(120.0, 20.0)), kurbo::PathEl::LineTo(Point::new(180.0, 80.0))]);
    assert_eq!((pen.width.get(), pen.cap, pen.join), (3.0, Cap::Round, Join::Bevel));
    let stroke = match &pen.color {
        Color::Srgb(stroke) => Ok(stroke),
        Color::Cmyk(_) | Color::Spot { .. } => Err(Failure::Missing(Location::caller())),
    }?;
    assert_eq!(stroke.components, [0.0, 0.0, 1.0]);
    Ok(())
}

#[rstest]
#[case::left(Rect::new(0.0, 0.0, 80.0, 100.0), &[Rect::new(10.0, 10.0, 40.0, 40.0)])]
#[case::right(Rect::new(100.0, 0.0, 200.0, 100.0), &[Rect::new(120.0, 20.0, 180.0, 80.0)])]
#[case::empty(Rect::new(80.0, 0.0, 100.0, 100.0), &[])]
fn paths_filters_by_area_in_display_coordinates(#[case] area: Rect, #[case] expected: &[Rect]) -> Result<(), Failure> {
    let doc = raw_pdf([b"1 0 0 rg 10 60 30 30 re f 0 0 1 RG 120 80 m 180 20 l S"])?;
    let extracted = paths(&doc, [0], Some(area), TOLERANCE)?;
    let [page] = extracted.as_array::<1>().ok_or(Location::caller())?;
    let bounds = page
        .elements()?
        .iter()
        .map(|element| match element {
            Element::Fill { region, .. } => Ok(region.bounding_box()),
            Element::Stroke { path, .. } => Ok(path.bounding_box()),
            Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => Err(Failure::Missing(Location::caller())),
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(bounds, expected);
    Ok(())
}

#[test]
fn paths_resolves_layer_names_and_visibility_from_pdf_optional_content() -> Result<(), Failure> {
    use hayro_syntax::object::ObjectIdentifier;
    use pdf_oxide::object::ObjectRef;
    use rasm_drawing::Visibility;
    use rasm_pdf::layers::{Event, Session};

    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (properties, [red, blue]) = optional_content(&mut pdf, &mut ids, [("Red Geometry", Visibility::Visible), ("Blue Geometry", Visibility::Hidden)]);
    let paint = b"/OC /A BDC 1 0 0 rg 10 60 30 30 re f EMC /OC /B BDC 0 0 1 rg 120 20 60 60 re f EMC";
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [paint], |_, page| {
        page.resources().insert(Name(b"Properties")).dict().pair(Name(b"A"), red).pair(Name(b"B"), blue);
    })?;
    pdf.catalog(ids.bump()).pages(tree).pair(Name(b"OCProperties"), properties);
    let document = Document::new(pdf.finish(), None)?;
    let extracted = paths(&document, [0], None, TOLERANCE)?;
    let [page] = extracted.as_array::<1>().ok_or(Location::caller())?;
    let [red, blue] = [red, blue].try_map(|reference| u32::try_from(reference.get()))?;
    let [visible] = page.marks.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(visible.layer, Some(ObjectIdentifier::new(red, 0)));
    assert_eq!(visible.display_path().bounding_box(), Rect::new(10.0, 10.0, 40.0, 40.0));
    let mut session = Session::new(&document)?.ok_or(Location::caller())?;
    session.show(ObjectRef::new(blue, 0), Visibility::Visible)?;
    let preview = session.preview(Event::View)?;
    let extracted = paths(&preview, [0], None, TOLERANCE)?;
    let [page] = extracted.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(page.marks.iter().map(|mark| (mark.layer, mark.display_path().bounding_box())).collect::<Vec<_>>(), [
        (Some(ObjectIdentifier::new(red, 0)), Rect::new(10.0, 10.0, 40.0, 40.0)),
        (Some(ObjectIdentifier::new(blue, 0)), Rect::new(120.0, 20.0, 180.0, 80.0)),
    ]);
    Ok(())
}

#[test]
fn affine_fill_keeps_all_corners_and_snaps_to_edges_or_vertices() -> Result<(), Failure> {
    let doc = raw_pdf([b"q 1 .5 .75 1 0 0 cm 20 20 40 20 re f Q"])?;
    let read = paths(&doc, [0], None, TOLERANCE)?;
    let [page] = read.as_array::<1>().ok_or(Location::caller())?;
    let [mark] = page.marks.as_array::<1>().ok_or(Location::caller())?;
    let ink = mark.ink()?;
    assert_abs_diff_eq!(ink.area().abs(), 500.0, epsilon = 1.0e-6);
    assert_eq!(ink.bounding_box(), Rect::new(35.0, 30.0, 90.0, 70.0));
    assert_eq!(ink.as_rect(), None);
    let index = page.snap_index()?;
    let nearby = PositiveFinite::new(2.5)?;
    let point = Point::new(56.0, 62.0);
    let nearest = index.nearest(point, nearby, SnapTarget::Edge).ok_or(Location::caller())?;
    assert_eq!(nearest.point(), Point::new(55.0, 60.0));
    assert_matches!(index.nearest(point, nearby, SnapTarget::Vertex), None);
    let corner = index.nearest(Point::new(35.25, 70.25), nearby, SnapTarget::Vertex).ok_or(Location::caller())?;
    assert_eq!(corner.point(), Point::new(35.0, 70.0));
    Ok(())
}

#[test]
fn clips_the_whole_anisotropic_stroke_and_indexes_only_its_visible_centerline() -> Result<(), Failure> {
    let doc = raw_pdf([b"q 0 0 m 50 50 l 100 0 l h W n 2 0 0 3 0 0 cm 8 w 0 10 m 50 10 l S Q"])?;
    let read = paths(&doc, [0], None, TOLERANCE)?;
    let [page] = read.as_array::<1>().ok_or(Location::caller())?;
    let [mark] = page.marks.as_array::<1>().ok_or(Location::caller())?;
    let ink = mark.ink()?;
    assert_abs_diff_eq!(ink.area().abs(), 960.0, epsilon = 1.0e-6);
    assert_eq!(ink.bounding_box(), Rect::new(18.0, 58.0, 82.0, 82.0));
    let index = page.snap_index()?;
    let nearby = PositiveFinite::new(3.0)?;
    assert_matches!(index.nearest(Point::new(15.0, 70.0), nearby, SnapTarget::Edge), None);
    let endpoint = index.nearest(Point::new(29.0, 71.0), nearby, SnapTarget::Vertex).ok_or(Location::caller())?;
    assert_eq!(endpoint.point(), Point::new(30.0, 70.0));
    Ok(())
}

#[test]
fn projects_to_cubic_segments_and_does_not_snap_to_dash_gaps() -> Result<(), Failure> {
    let doc = raw_pdf([b"10 80 m 10 20 90 20 90 80 c S [8 12] 0 d 10 10 m 90 10 l S"])?;
    let read = paths(&doc, [0], None, TOLERANCE)?;
    let [page] = read.as_array::<1>().ok_or(Location::caller())?;
    let index = page.snap_index()?;
    let nearby = PositiveFinite::new(3.0)?;
    let curve = CubicBez::new((10.0, 20.0), (10.0, 80.0), (90.0, 80.0), (90.0, 20.0));
    let parameter = 0.37;
    let expected = curve.eval(parameter);
    let normal = curve.deriv().eval(parameter).to_vec2().turn_90().normalize();
    let projected = index.nearest(expected + 2.0 * normal, nearby, SnapTarget::Edge).ok_or(Location::caller())?;
    assert_abs_diff_eq!(projected.point().distance(expected), 0.0, epsilon = TOLERANCE.get());
    assert_matches!(projected.segment, kurbo::PathSeg::Cubic(_));
    assert_matches!(index.nearest(Point::new(24.0, 90.0), nearby, SnapTarget::Edge), None);
    Ok(())
}

#[test]
fn snaps_calibration_and_measurement_to_engineering_linework() -> Result<(), Failure> {
    let document = raw_pdf([b"20 10 m 140 10 l 140 60 l S"])?;
    let drawn = paths(&document, [0], None, TOLERANCE)?;
    let [page] = drawn.as_array::<1>().ok_or(Location::caller())?;
    let snap = page.snap_index()?;
    let tolerance = PositiveFinite::new(3.0)?;
    let [start, corner, end] = [(21.0, 89.0), (139.0, 91.0), (142.0, 40.0)].try_map(|point| {
        snap.nearest(Point::from(point), tolerance, SnapTarget::Vertex).map(Snap::point).ok_or(Location::caller())
    })?;
    let area = page.size.to_rect();
    let calibrated = calibrate(&document, [(
        0, Calibration { area, reference: Line::new(start, corner), distance: PositiveLength::try_new(Length::new::<meter>(12.0))?, unit: Units::meter, .. },
    )])?;
    let measured = measures(&calibrated, 0)?;
    let viewport = locate(&measured, Point::new(139.0, 70.0)).ok_or(Location::caller())?;
    assert_abs_diff_eq!(viewport.distance(Line::new(corner, end)).get::<meter>(), 5.0, epsilon = 1.0e-6);
    Ok(())
}
