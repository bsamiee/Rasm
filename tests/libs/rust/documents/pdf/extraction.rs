use core::assert_matches;

use approx::assert_abs_diff_eq;
use kurbo::{Cap, Join, Point, Rect, Shape as _, Size};
use lopdf::{Dictionary, Object, Stream, dictionary};
use rasm_drawing::{Color, Element};
use rasm_pdf::{Document, PdfError, Subject, extract, paths};
use rstest::rstest;

use crate::{Failure, Missing, TOLERANCE};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn raw_pdf(streams: &[&[u8]]) -> Result<Document, Failure> {
    let mut structure = lopdf::Document::with_version("1.7");
    let pages = structure.try_new_object_id()?;
    let font = structure.try_add_object(dictionary! { "Type" => "Font", "Subtype" => "Type1", "BaseFont" => "Helvetica" })?;
    let children = streams
        .iter()
        .map(|stream| {
            let content = structure.try_add_object(Stream::new(Dictionary::new(), stream.to_vec()))?;
            structure
                .try_add_object(dictionary! {
                    "Type" => "Page", "Parent" => pages,
                    "MediaBox" => vec![Object::from(0), Object::from(0), Object::from(200), Object::from(100)],
                    "Resources" => dictionary! { "Font" => dictionary! { "F1" => font } },
                    "Contents" => content,
                })
                .map(Object::Reference)
        })
        .try_collect::<Vec<_>>()?;
    structure.set_object(pages, dictionary! { "Type" => "Pages", "Count" => i64::try_from(children.len()).map_err(lopdf::Error::from)?, "Kids" => children });
    let root = structure.try_add_object(dictionary! { "Type" => "Catalog", "Pages" => pages })?;
    structure.trailer.set("Root", root);
    let mut bytes = Vec::new();
    structure.save_to(&mut bytes)?;
    Ok(Document::new(bytes, None)?)
}

#[test]
fn extract_reads_requested_text_in_request_order_with_duplicates() -> Result<(), Failure> {
    let doc = raw_pdf(&[b"BT /F1 12 Tf 20 60 Td (first) Tj ET", b"BT /F1 12 Tf 20 60 Td (second) Tj ET"])?;
    assert_eq!(extract(&doc, [1, 0, 1], |engine, index| engine.extract_text(index).map(|text| text.trim().to_owned()))?, ["second", "first", "second"]);
    assert_eq!(extract(&doc, [], pdf_oxide::PdfDocument::extract_text)?, Vec::<String>::new());
    Ok(())
}

#[test]
fn extract_accumulates_page_refusals_without_calling_reader_on_invalid_indices() -> Result<(), Failure> {
    let doc = raw_pdf(&[b"", b""])?;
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
fn paths_decodes_geometry_color_width_cap_and_join_from_pdf_operators() -> Result<(), Failure> {
    let doc = raw_pdf(&[b"1 0 0 rg 10 60 30 30 re f 0 0 1 RG 3 w 1 J 2 j 120 80 m 180 20 l S"])?;
    let extracted = paths(&doc, [0], None, TOLERANCE)?;
    let [page] = extracted.as_array::<1>().ok_or(Failure::Missing(Missing::OneExtractedPage))?;
    assert_eq!(page.size, Size::new(200.0, 100.0));
    assert_eq!(page.layers, Vec::new());
    let (region, fill, path, pen) = match &page.elements {
        [Element::Fill { region, color: Color::Srgb(fill), .. }, Element::Stroke { path, pen, .. }] => Ok((region, fill, path, pen)),
        _ => Err(Failure::Missing(Missing::RedRectangleFollowedByBlueStroke)),
    }?;
    assert_eq!(region.bounding_box(), Rect::new(10.0, 10.0, 40.0, 40.0));
    assert_abs_diff_eq!(region.area().abs(), 900.0, epsilon = 1.0e-6);
    assert_eq!(fill.components, [1.0, 0.0, 0.0]);
    assert_eq!(path.elements(), [kurbo::PathEl::MoveTo(Point::new(120.0, 20.0)), kurbo::PathEl::LineTo(Point::new(180.0, 80.0))]);
    assert_eq!((pen.width.get(), pen.cap, pen.join), (3.0, Cap::Round, Join::Bevel));
    let stroke = match &pen.color {
        Color::Srgb(stroke) => Ok(stroke),
        Color::Cmyk(_) | Color::Spot { .. } => Err(Failure::Missing(Missing::SrgbStroke)),
    }?;
    assert_eq!(stroke.components, [0.0, 0.0, 1.0]);
    Ok(())
}

#[rstest]
#[case::left(Rect::new(0.0, 0.0, 80.0, 100.0), &[Rect::new(10.0, 10.0, 40.0, 40.0)])]
#[case::right(Rect::new(100.0, 0.0, 200.0, 100.0), &[Rect::new(120.0, 20.0, 180.0, 80.0)])]
#[case::empty(Rect::new(80.0, 0.0, 100.0, 100.0), &[])]
fn paths_filters_by_area_in_display_coordinates(#[case] area: Rect, #[case] expected: &[Rect]) -> Result<(), Failure> {
    let doc = raw_pdf(&[b"1 0 0 rg 10 60 30 30 re f 0 0 1 RG 120 80 m 180 20 l S"])?;
    let extracted = paths(&doc, [0], Some(area), TOLERANCE)?;
    let [page] = extracted.as_array::<1>().ok_or(Failure::Missing(Missing::OneExtractedPage))?;
    let bounds = page
        .elements
        .iter()
        .map(|element| match element {
            Element::Fill { region, .. } => Ok(region.bounding_box()),
            Element::Stroke { path, .. } => Ok(path.bounding_box()),
            Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => Err(Failure::Missing(Missing::PathElement)),
        })
        .try_collect::<Vec<_>>()?;
    assert_eq!(bounds, expected);
    Ok(())
}

#[test]
fn paths_resolves_layer_names_and_visibility_from_pdf_optional_content() -> Result<(), Failure> {
    use rasm_drawing::Visibility;

    let source = raw_pdf(&[b"/OC /A BDC 1 0 0 rg 10 60 30 30 re f EMC /OC /B BDC 0 0 1 rg 120 20 60 60 re f EMC"])?;
    let mut structure = lopdf::Document::load_mem(source.data().as_ref())?;
    let red = structure.try_add_object(dictionary! { "Type" => "OCG", "Name" => lopdf::text_string("Red Geometry") })?;
    let blue = structure.try_add_object(dictionary! { "Type" => "OCG", "Name" => lopdf::text_string("Blue Geometry") })?;
    let page_id = structure.page_iter().next().ok_or(Failure::Missing(Missing::Page))?;
    structure.get_dictionary_mut(page_id)?.get_mut(b"Resources")?.as_dict_mut()?.set("Properties", dictionary! { "A" => red, "B" => blue });
    structure.catalog_mut()?.set(
        "OCProperties",
        dictionary! {
            "OCGs" => vec![Object::Reference(red), Object::Reference(blue)],
            "D" => dictionary! { "BaseState" => "ON", "ON" => vec![Object::Reference(red)], "OFF" => vec![Object::Reference(blue)] }
        },
    );
    let mut bytes = Vec::new();
    structure.save_to(&mut bytes)?;
    let document = Document::new(bytes, None)?;
    let extracted = paths(&document, [0], None, TOLERANCE)?;
    let [page] = extracted.as_array::<1>().ok_or(Failure::Missing(Missing::OneExtractedPage))?;
    assert_eq!(page.elements, []);
    let layers = page
        .layers
        .iter()
        .map(|layer| {
            let (region, color) = match &layer.elements {
                [Element::Fill { region, color: Color::Srgb(color), .. }] => Ok((region, color)),
                _ => Err(Failure::Missing(Missing::OneFilledPathPerLayer)),
            }?;
            Ok((layer.name.as_ref(), layer.view, layer.print, region.bounding_box(), color.components))
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    assert_eq!(
        layers,
        [
            ("Red Geometry", Visibility::Visible, Visibility::Visible, Rect::new(10.0, 10.0, 40.0, 40.0), [1.0, 0.0, 0.0]),
            ("Blue Geometry", Visibility::Hidden, Visibility::Hidden, Rect::new(120.0, 20.0, 180.0, 80.0), [0.0, 0.0, 1.0]),
        ]
    );
    Ok(())
}

#[test]
fn extract_attributes_reader_errors_to_original_page_indices() -> Result<(), Failure> {
    let doc = raw_pdf(&[b"", b""])?;
    let refused = extract(&doc, [1, 0, 1], |_, index| Err::<(), _>(PdfError::Numbering(index)));
    assert_matches!(
        refused,
        Err(PdfError::Refused(errors)) if matches!(errors.as_ref(), [
            (Subject::Page(1), PdfError::Numbering(1)),
            (Subject::Page(0), PdfError::Numbering(0)),
            (Subject::Page(1), PdfError::Numbering(1))
        ])
    );
    Ok(())
}
