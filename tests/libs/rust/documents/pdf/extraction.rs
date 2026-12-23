use core::assert_matches;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use kurbo::{Cap, Join, Point, Rect, Shape as _, Size};
use pdf_writer::{Name, Pdf, Ref};
use rasm_drawing::{Color, Element};
use rasm_pdf::extraction::{extract, page_results, paths};
use rasm_pdf::{Document, PdfError, Subject};
use rstest::rstest;

use crate::errors::Failure;
use crate::fixtures::{RAW_SIZE, TOLERANCE, optional_content, raw_pages, raw_pdf};

// --- [TESTS] ---------------------------------------------------------------------------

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
fn paths_decodes_geometry_color_width_cap_and_join_from_pdf_operators() -> Result<(), Failure> {
    let doc = raw_pdf([b"1 0 0 rg 10 60 30 30 re f 0 0 1 RG 3 w 1 J 2 j 120 80 m 180 20 l S"])?;
    let extracted = paths(&doc, [0], None, TOLERANCE)?;
    let [page] = extracted.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(page.size, Size::new(200.0, 100.0));
    assert_eq!(page.layers, Vec::new());
    let (region, fill, path, pen) = match &page.elements {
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
        .elements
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
    use rasm_drawing::Visibility;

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
    assert_eq!(page.elements, []);
    let layers = page
        .layers
        .iter()
        .map(|layer| {
            let (region, color) = match &layer.elements {
                [Element::Fill { region, color: Color::Srgb(color), .. }] => Ok((region, color)),
                _ => Err(Failure::Missing(Location::caller())),
            }?;
            Ok((layer.name.as_ref(), layer.view, layer.print, region.bounding_box(), color.components))
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    assert_eq!(layers, [
        ("Red Geometry", Visibility::Visible, Visibility::Visible, Rect::new(10.0, 10.0, 40.0, 40.0), [1.0, 0.0, 0.0]),
        ("Blue Geometry", Visibility::Hidden, Visibility::Hidden, Rect::new(120.0, 20.0, 180.0, 80.0), [0.0, 0.0, 1.0]),
    ]);
    Ok(())
}
