use core::assert_matches;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use hayro_interpret::InterpreterSettings;
use image::ExtendedColorType;
use image::codecs::jpeg::JpegEncoder;
use kurbo::{Point, Rect, Size};
use pdf_writer::{Filter, Finish as _, Name, Pdf, Ref};
use rasm_drawing::Visibility;
use rasm_pdf::extraction::resources::inventory;
use rasm_pdf::{Document, PdfError};
use uom::si::linear_number_density::per_inch;

use crate::errors::Failure;
use crate::fixtures::{RAW_SIZE, optional_content, raw_pages, raw_pdf};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn inventory_distinguishes_shared_paint_from_declarations_inside_forms() -> Result<(), Failure> {
    let mut jpeg = Vec::new();
    JpegEncoder::new(&mut jpeg).encode(&[20; 24], 2, 4, ExtendedColorType::Rgb8).map_err(PdfError::from)?;

    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [outer, inner, used, unused] = core::array::from_fn(|_| ids.bump());
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b"q 0 0 37 100 re W n 1 0 0 1 20 30 cm /Outer Do Q q 1 0 0 1 70 30 cm /Outer Do Q"], |_, page| {
        page.resources().x_objects().pair(Name(b"Outer"), outer).pair(Name(b"Tile"), unused);
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    let bounds = pdf_writer::Rect::new(0.0, 0.0, 100.0, 100.0);
    pdf.form_xobject(outer, b"/Tile Do").bbox(bounds).matrix([1.0, 0.0, 0.0, 1.0, 2.0, 3.0]).resources().x_objects().pair(Name(b"Tile"), inner);
    pdf.form_xobject(inner, b"q 20 15 0 40 1 2 cm /Tile Do Q").bbox(bounds).matrix([1.0, 0.0, 0.0, 1.0, 5.0, 7.0]).resources().x_objects().pair(Name(b"Tile"), used).pair(Name(b"Ancestor"), outer);
    pdf.image_xobject(unused, &[0]).width(1).height(1).bits_per_component(8).color_space().device_gray();
    let mut image = pdf.image_xobject(used, &jpeg);
    image.width(2).height(4).bits_per_component(8).color_space().device_rgb();
    image.filter(Filter::DctDecode);
    image.finish();

    let document = Document::new(pdf.finish(), None)?;
    let found = inventory(&document, 0, &InterpreterSettings::default())?;
    let [first, second] = found.images.as_array::<2>().ok_or(Location::caller())?;
    assert_eq!(found.size, Size::new(200.0, 100.0));
    assert_eq!(found.declarations.len(), 3);
    let top_scope = found.declarations.first().ok_or(Location::caller())?;
    let (name, declared) = top_scope.images().next().ok_or(Location::caller())?;
    let source = first.source.as_ref().ok_or(Location::caller())?;
    assert_eq!(name.as_ref(), b"Tile");
    assert_ne!(source.obj_id(), declared.obj_id());
    assert_eq!(Some(source.obj_id()), second.source.as_ref().map(hayro_syntax::object::Stream::obj_id));
    assert_eq!(first.bounds(), Rect::new(28.0, 3.0, 48.0, 58.0));
    assert_eq!(first.clipped_bounds(), Some(Rect::new(28.0, 3.0, 37.0, 58.0)));
    assert_eq!(second.bounds(), Rect::new(78.0, 3.0, 98.0, 58.0));
    assert_eq!(second.clipped_bounds(), Some(second.bounds()));
    assert_eq!(first.transform * Point::ORIGIN, Point::new(28.0, 18.0));
    let [across, down] = first.resolution().try_map(|axis| axis.ok_or(Location::caller()))?;
    assert_abs_diff_eq!(across.get::<per_inch>(), 5.76);
    assert_abs_diff_eq!(down.get::<per_inch>(), 7.2);
    let (format, bytes) = first.original().ok_or(Location::caller())?;
    assert_eq!(format, pdf_oxide::elements::ImageFormat::Jpeg);
    assert_eq!(bytes.as_ref(), jpeg.as_slice());
    Ok(())
}

#[test]
fn inventory_keeps_inherited_fonts_and_inline_image_on_the_rotated_crop() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let content = b"q 16 0 0 8 20 30 cm BI /W 1 /H 1 /BPC 8 /CS /G ID \0 EI Q";
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [content], |_, page| {
        page.crop_box(pdf_writer::Rect::new(10.0, 20.0, 110.0, 70.0)).rotate(90).pair(Name(b"UserUnit"), 2);
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    let document = Document::new(pdf.finish(), None)?;
    let found = inventory(&document, 0, &InterpreterSettings::default())?;
    let mut fonts = found.fonts();
    let font = fonts.next().ok_or(Location::caller())?;
    assert_eq!(font.name.as_ref(), b"F1");
    assert_eq!(font.base_name().as_deref(), Some(b"Helvetica".as_slice()));
    assert!(!font.is_embedded());
    assert!(fonts.next().is_none());
    let [inline] = found.images.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(found.size, Size::new(100.0, 200.0));
    assert_eq!(inline.bounds(), Rect::new(20.0, 20.0, 36.0, 52.0));
    assert_eq!(inline.pixels, [1, 1]);
    assert_eq!(inline.bits_per_component, Some(8));
    assert_eq!(inline.source, None);
    assert_eq!(inline.original(), None);
    Ok(())
}

#[test]
fn inventory_reports_declared_spot_plates_on_unpainted_resources() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let tint = ids.bump();
    pdf.post_script_function(tint, b"{ exch pop }").domain([0.0, 1.0, 0.0, 1.0]).range([0.0, 1.0]);
    let (tree, [_page]) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b""], |_, page| {
        let mut resources = page.resources();
        let mut spaces = resources.color_spaces();
        [(Name(b"Brand"), Name(b"Brand Orange")), (Name(b"Process"), Name(b"Black"))].into_iter().for_each(|(resource, colorant)| {
            let mut separation = spaces.insert(resource).start::<pdf_writer::writers::ColorSpace<'_>>().separation(colorant);
            separation.alternate_color_space().device_gray();
            separation.tint_exponential().domain([0.0, 1.0]).n(1.0);
        });
        let process = Name(b"Gray Process");
        let mut multichannel = spaces.insert(Name(b"Mixed")).start::<pdf_writer::writers::ColorSpace<'_>>().device_n([Name(b"Coating"), process]);
        multichannel.alternate_color_space().device_gray();
        multichannel.tint_ref(tint);
        multichannel.attrs().process().color_space(Name(b"DeviceGray")).components([process]);
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    let document = Document::new(pdf.finish(), None)?;
    let found = inventory(&document, 0, &InterpreterSettings::default())?;
    assert_eq!(found.images.len(), 0);
    let expected = [b"Brand Orange".as_slice(), b"Coating"].map(hayro_syntax::object::Name::new_unescaped);
    assert_eq!(found.spot_colorants(), expected.into());
    Ok(())
}

#[test]
fn inventory_keeps_hidden_layer_declarations_separate_from_paint() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (catalog_properties, [shown, hidden]) = optional_content(&mut pdf, &mut ids, [("Visible", Visibility::Visible), ("Hidden", Visibility::Hidden)]);
    let image = ids.bump();
    let content = b"/OC /A BDC q 10 0 0 10 20 30 cm /Tile Do Q EMC /OC /B BDC q 10 0 0 10 40 30 cm /Tile Do Q EMC";
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [content], |_, page| {
        let mut resources = page.resources();
        resources.x_objects().pair(Name(b"Tile"), image);
        resources.insert(Name(b"Properties")).dict().pair(Name(b"A"), shown).pair(Name(b"B"), hidden);
    })?;
    pdf.catalog(ids.bump()).pages(tree).pair(Name(b"OCProperties"), catalog_properties);
    pdf.image_xobject(image, &[100]).width(1).height(1).bits_per_component(8).color_space().device_gray();
    let document = Document::new(pdf.finish(), None)?;
    let found = inventory(&document, 0, &InterpreterSettings::default())?;
    let [visible] = found.images.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(visible.bounds(), Rect::new(20.0, 60.0, 30.0, 70.0));
    let scope = found.declarations.first().ok_or(Location::caller())?;
    let labels = scope.resources.properties.keys().collect::<std::collections::BTreeSet<_>>();
    assert_eq!(labels, [hayro_syntax::object::Name::new_unescaped(b"A"), hayro_syntax::object::Name::new_unescaped(b"B")].into());
    Ok(())
}

#[test]
fn inventory_returns_page_error_for_a_missing_page() -> Result<(), Failure> {
    let document = raw_pdf([b""])?;
    assert_matches!(inventory(&document, 1, &InterpreterSettings::default()), Err(PdfError::Page { index: 1, count: 1 }));
    Ok(())
}
