use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;
use std::io::Cursor;
use std::sync::Arc;

use color::{OpaqueColor, Srgb};
use krilla::configure::{Accessibility, Archival, ConfigurationBuilder, PdfVersion, ValidationError};
use krilla::embed::{AssociationKind, EmbeddedFile, MimeType};
use krilla::error::KrillaError;
use krilla::metadata::DateTime;
use krilla::{SerializeSettings, geom, tagging};
use kurbo::{Affine, Line, Rect, Shape as _, Size, Vec2};
use linebender_resource_handle::{Blob, FontData};
use linesweeper::FillRule;
use lopdf::content::Content;
use lopdf::{Object, decode_text_string};
use nonempty_collections::nev;
use rasm_drawing::pages::{Destination, Layer, Link, Page, Scale, Viewport};
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::{Alignment, Dashes, Linetype, Pen};
use rasm_drawing::text::{Glyph, GlyphRun, Text};
use rasm_drawing::{Cmyk, Color, Element, LineworkError, Path, Placement, Side, Target};
use rasm_pdf::authoring::standards::Standards;
use rasm_pdf::authoring::{Options, Paper, Structure, TagError, author, scan};
use rasm_pdf::placement::Boundary;
use rasm_pdf::proofs::Renderer;
use rasm_pdf::{PdfError, Refusal, Subject};
use rstest::rstest;
use skrifa::instance::{self, LocationRef};
use skrifa::{FontRef, MetadataProvider as _};
use strict_num::NormalizedF64;
use tiff::encoder::colortype::{CMYK8, ColorType, Gray8, RGB8, RGB16};
use tiff::encoder::{Rational, TiffEncoder, TiffValue};
use tiff::tags::{PhotometricInterpretation, PlanarConfiguration, ResolutionUnit, Tag};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use xmp_writer::Namespace;

use crate::errors::Failure;
use crate::fixtures::{TOLERANCE, base_options, filled_layer, has_name, raster, raw_pdf, rect_fill, simple_page};

// --- [FIXTURES] ------------------------------------------------------------------------

fn attachment(path: &str, bytes: &[u8]) -> EmbeddedFile {
    EmbeddedFile {
        path: path.to_owned(),
        mime_type: MimeType::new("text/plain"),
        description: Some("Notes".to_owned()),
        association_kind: AssociationKind::Supplement,
        data: bytes.to_vec().into(),
        compress: Some(true),
        location: None,
        modification_date: None,
    }
}

fn stroke(line: Line, pen: Pen, linetype: Option<Linetype>) -> Result<Element, Failure> {
    let path = Path::try_new(line.to_path(TOLERANCE.get())).map_err(LineworkError::from)?;
    Ok(Element::Stroke { path, pen, linetype })
}

fn write_frame<C>(encoder: &mut TiffEncoder<&mut Cursor<Vec<u8>>>, [width, height]: [u32; 2], dpi: u32, data: &[C::Inner]) -> tiff::TiffResult<()>
where
    C: ColorType,
    [C::Inner]: TiffValue,
{
    let mut frame = encoder.new_image::<C>(width, height)?;
    frame.resolution(ResolutionUnit::Inch, Rational { n: dpi, d: 1 });
    frame.write_data(data)
}

fn write_planes(encoder: &mut TiffEncoder<&mut Cursor<Vec<u8>>>, [width, height]: [u32; 2], depth: u16, color: PhotometricInterpretation, planes: &[&[u8]]) -> Result<(), Failure> {
    let mut frame = encoder.image_directory()?;
    let count = u16::try_from(planes.len())?;
    let offsets = planes.iter().map(|&data| u32::try_from(frame.write_data(data)?).map_err(Failure::from)).collect::<Result<Vec<_>, _>>()?;
    let lengths = planes.iter().map(|data| u32::try_from(data.len())).collect::<Result<Vec<_>, _>>()?;
    frame.write_tag(Tag::ImageWidth, width)?;
    frame.write_tag(Tag::ImageLength, height)?;
    frame.write_tag(Tag::BitsPerSample, vec![depth; planes.len()].as_slice())?;
    frame.write_tag(Tag::PhotometricInterpretation, color.to_u16())?;
    frame.write_tag(Tag::SamplesPerPixel, count)?;
    frame.write_tag(Tag::RowsPerStrip, height)?;
    frame.write_tag(Tag::PlanarConfiguration, PlanarConfiguration::Planar.to_u16())?;
    frame.write_tag(Tag::StripOffsets, offsets.as_slice())?;
    frame.write_tag(Tag::StripByteCounts, lengths.as_slice())?;
    frame.write_tag(Tag::ResolutionUnit, ResolutionUnit::Inch.to_u16())?;
    [Tag::XResolution, Tag::YResolution].into_iter().try_for_each(|tag| frame.write_tag(tag, Rational { n: 72, d: 1 }))?;
    Ok(frame.finish()?)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PAGE_CONTENT]

#[test]
fn placed_pages_share_a_source_and_keep_the_page_selection() -> Result<(), Failure> {
    let source = raw_pdf([b"1 0 0 rg 0 0 200 100 re f", b"0 0 1 rg 0 0 200 100 re f"])?;
    let bytes = Arc::<[u8]>::from(source.bytes());
    let page = |indices: [usize; 3]| {
        let elements = indices
            .into_iter()
            .enumerate()
            .map(|(slot, page)| {
                let transform = Affine::scale_non_uniform(40.0, 20.0).then_translate(Vec2::new(40.0 * slot as f64, 0.0));
                Ok::<_, Failure>(Element::Placed { content: rasm_drawing::Content::Pdf { bytes: bytes.clone(), page }, placement: Placement::try_new(transform)?, .. })
            })
            .collect::<Result<_, _>>()?;
        simple_page(Size::new(120.0, 20.0), vec![Layer { name: Arc::from("Images"), elements, .. }])
    };
    let document = author([page([1, 0, 1])?], base_options()?)?;
    let image = Renderer::new(&document, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!([20, 60, 100].map(|x| image.get_pixel(x, 10).0), [[0, 0, 255, 255], [255, 0, 0, 255], [0, 0, 255, 255]]);
    assert_matches!(author([page([1, 2, 0])?], base_options()?), Err(PdfError::Refused(errors))
        if matches!(errors.first(), (Subject::Element { index: 1, .. }, PdfError::Page { index: 2, count: 2 })));
    Ok(())
}

#[rstest]
#[case::keep_inside(Side::Inside, [[255; 4], [0, 0, 0, 255], [255; 4]])]
#[case::keep_outside(Side::Outside, [[0, 0, 0, 255], [255; 4], [0, 0, 0, 255]])]
fn authored_clip_only_paints_retained_side(#[case] keep: Side, #[case] expected: [[u8; 4]; 3]) -> Result<(), Failure> {
    let pen = Pen { width: as_const!(PositiveFinite, 4.0), color: Color::Srgb(OpaqueColor::new([0.0; 3])), .. };
    let clipped =
        Element::Clip { region: Region::new(Rect::new(30.0, 30.0, 70.0, 70.0), FillRule::NonZero, TOLERANCE)?, keep, elements: vec![stroke(Line::new((0.0, 0.0), (100.0, 100.0)), pen, None)?].into() };
    let page = simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("Clipped"), elements: vec![clipped], .. }])?;
    let pdf = author([page], base_options()?)?;
    let image = Renderer::new(&pdf, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!([(10, 10), (50, 50), (83, 83)].map(|(x, y)| image.get_pixel(x, y).0), expected);
    Ok(())
}

#[test]
fn outside_clip_uses_the_configured_surface() -> Result<(), Failure> {
    let region = Region::new(Rect::new(70.0, 10.0, 110.0, 50.0), FillRule::NonZero, TOLERANCE)?;
    let fill = rect_fill(Rect::new(10.0, 10.0, 130.0, 50.0), [0.0; 3])?;
    let elements = vec![Element::Clip { region, keep: Side::Outside, elements: vec![fill].into() }];
    let page = simple_page(Size::new(90.0, 60.0), vec![Layer { name: Arc::from("Clipped artwork"), elements, .. }])?;
    let options = Options { page_settings: [(0, Paper { surface: geom::Size::from_wh(140.0, 60.0), .. })].into(), ..base_options()?.clone() };
    let pdf = author([page], &options)?;
    let image = Renderer::new(&pdf, &raster(72.0)?)?.render(0, None)?.image;
    assert_eq!([50, 80, 100, 120].map(|x| image.get_pixel(x, 30).0), [[0, 0, 0, 255], [255; 4], [255; 4], [0, 0, 0, 255]]);
    Ok(())
}

#[test]
fn author_emits_cmyk_spot_color_and_dashes() -> Result<(), Failure> {
    let rect = Rect::new(10.0, 10.0, 90.0, 70.0);
    let region = Region::new(rect, FillRule::NonZero, TOLERANCE)?;
    let cmyk = Cmyk { cyan: 51, magenta: 102, yellow: 153, black: 204 };
    let dashes = Dashes::try_new(nev![4.0, 2.0])?;
    let pen = Pen { width: as_const!(PositiveFinite, 1.5), color: Color::Spot { name: Arc::from("Pantone-Test"), tint: 204, alternate: cmyk }, .. };
    let linetype = Linetype { dashes, alignment: Alignment::Center, target: Target::Model };
    let dashed_stroke = stroke(Line::new((10.0, 10.0), (90.0, 10.0)), pen, Some(linetype))?;
    let cmyk_fill = Element::Fill { region, color: Color::Cmyk(cmyk), opacity: NormalizedF64::new(0.75).ok_or(Location::caller())? };
    let page = simple_page(Size::new(200.0, 150.0), vec![Layer { name: Arc::from("Art"), elements: vec![cmyk_fill, dashed_stroke], .. }])?;
    let document = author([page], base_options()?)?;

    let pdf = lopdf::Document::load_mem(document.bytes())?;
    let names = ["k", "d", "SCN"];
    let operators = pdf
        .objects
        .values()
        .filter_map(|object| match object {
            Object::Stream(stream) if has_name(&stream.dict, b"Subtype", b"Form") => Some(stream),
            _ => None,
        })
        .map(|form| {
            let bytes = form.get_plain_content()?;
            Content::decode_iter(&bytes).filter(|operation| operation.as_ref().map_or(true, |operation| names.contains(&operation.operator.as_str()))).collect::<Result<Vec<_>, _>>()
        })
        .collect::<Result<Vec<_>, _>>()?;
    let [cmyk_operator, dash, tint] = names.try_map(|name| operators.iter().flatten().find(|op| op.operator == name).ok_or(Location::caller()))?;
    let channels = cmyk_operator.operands.iter().map(Object::as_float_f64).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(channels.len(), 4);
    approx::assert_abs_diff_eq!(channels.as_slice(), &[0.2, 0.4, 0.6, 0.8][..], epsilon = 1.0e-5);
    let alpha = pdf
        .objects
        .values()
        .find_map(|object| match object {
            Object::Dictionary(dict) if dict.has(b"ca") => Some(dict.get(b"ca").and_then(Object::as_float_f64)),
            _ => None,
        })
        .transpose()?
        .ok_or(Location::caller())?;
    approx::assert_abs_diff_eq!(alpha, 0.75, epsilon = 1.0e-5);
    assert_eq!(dash.operands[0].as_array()?.iter().map(Object::as_float_f64).collect::<Result<Vec<_>, _>>()?, vec![4.0, 2.0]);
    let spot = pdf
        .objects
        .values()
        .find_map(|object| match object {
            Object::Array(array) if matches!(array.first(), Some(Object::Name(name)) if name == b"Separation") => Some(array),
            _ => None,
        })
        .ok_or(Location::caller())?;
    assert_eq!(spot[1].as_name()?, b"Pantone-Test");
    approx::assert_abs_diff_eq!(tint.operands[0].as_float_f64()?, 0.8, epsilon = 1.0e-5);
    Ok(())
}

#[test]
fn authored_glyph_clusters_preserve_unicode_text_in_independent_pdf_extraction() -> Result<(), Failure> {
    let (font, info) = typst_kit::fonts::embedded().find(|(_, info)| info.family == "Libertinus Serif").ok_or(Location::caller())?;
    let face = FontRef::from_index(font.data().as_slice(), font.index())?;
    let text = "AéZ";
    let metrics = face.glyph_metrics(instance::Size::new(12.0), LocationRef::default());
    let charmap = face.charmap();
    let glyphs = text
        .char_indices()
        .map(|(start, character)| {
            let id = charmap.map(character).ok_or(Location::caller())?;
            let width = metrics.advance_width(id).ok_or(Location::caller())?;
            Ok(Glyph { id: id.to_u32(), cluster: (start..start + character.len_utf8()).into(), advance: Vec2::new(f64::from(width), 0.0), offset: Vec2::ZERO })
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    let run = GlyphRun {
        font: FontData::new(Blob::new(Arc::new(font.data().clone())), font.index()),
        family: Arc::from(info.family),
        size: StrictlyPositiveFinite::new(12.0)?,
        variations: Arc::from([]),
        glyphs,
        text: Arc::from(text),
        placement: Placement::try_new(Affine::translate((15.0, 35.0)))?,
        target: Target::Model,
    };

    let mark = Element::Glyphs { run, color: Color::Srgb(OpaqueColor::new([0.0; 3])), .. };
    let page = simple_page(Size::new(120.0, 80.0), vec![Layer { name: Arc::from("Text"), elements: vec![mark], .. }])?;
    let pdf = author([page], base_options()?)?;
    let independent = pdf_oxide::PdfDocument::from_bytes(pdf.bytes().to_vec())?;
    assert_eq!(independent.extract_text(0)?.trim(), text);
    Ok(())
}

#[test]
fn missing_font_reports_element_location_and_source_text() -> Result<(), Failure> {
    let unshaped = Element::Text {
        text: Text { content: Arc::from("raw-text"), family: "sans-serif".into(), size: StrictlyPositiveFinite::new(12.0)?, placement: Placement::default(), .. },
        color: Color::Srgb(OpaqueColor::<Srgb>::new([0.0, 0.0, 0.0])),
        ..
    };
    let page = simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("TextLayer"), elements: vec![unshaped], .. }])?;
    let subject = Subject::Element { page: 0, layer: Arc::from("TextLayer"), index: 0 };
    assert_matches!(author([page], base_options()?).err(), Some(PdfError::Refused(errors)) if
        matches!(errors.first(), (found, PdfError::Typesetting { text, .. }) if found == &subject && text.as_ref() == "raw-text"));
    Ok(())
}

#[test]
fn author_shapes_text_in_the_supplied_font_catalog() -> Result<(), Failure> {
    let content = "Office des océans";
    let mark = Element::Text {
        text: Text { content: Arc::from(content), family: "Libertinus Serif".into(), size: StrictlyPositiveFinite::new(12.0)?, placement: Placement::try_new(Affine::translate((12.0, 30.0)))?, .. },
        color: Color::Srgb(OpaqueColor::new([0.0; 3])),
        ..
    };
    let page = simple_page(Size::new(120.0, 80.0), vec![Layer { name: Arc::from("Text"), elements: vec![mark], .. }])?;
    let published = author([page], base_options()?)?;
    let independent = pdf_oxide::PdfDocument::from_bytes(published.bytes().to_vec())?;
    assert_eq!(independent.extract_text(0)?.trim(), content);
    Ok(())
}

// --- [DOCUMENT_STRUCTURE]

#[test]
fn ordinary_pages_do_not_need_application_or_clock_and_preserve_native_dates() -> Result<(), Failure> {
    let page = simple_page(Size::new(120.0, 80.0), vec![filled_layer("Artwork".into(), [(Rect::new(10.0, 10.0, 70.0, 50.0), [0.1, 0.4, 0.7])])?])?;
    let mut options = Options::new(TOLERANCE);
    assert_eq!(author([&page], &options)?.page_count(), 1);
    options.metadata = options.metadata.creation_date(DateTime::new(2026).month(6).day(15).hour(10).minute(0).second(0).utc_offset_hour(0));
    let document = author([page], &options)?;
    let metadata = rasm_pdf::metadata::read(&document)?.xmp.ok_or(Location::caller())?;
    assert_eq!(metadata.text((Namespace::Xmp.url(), "CreateDate")).flatten().next(), Some("2026-06-15T10:00:00+00:00"));
    Ok(())
}

#[test]
fn page_fields_request_both_application_and_stamp() -> Result<(), Failure> {
    let page = Page { fields: [(Arc::from("sheet"), Arc::from("M-14"))].into(), ..simple_page(Size::new(120.0, 80.0), vec![])? };
    assert_matches!(author([&page], &Options::new(TOLERANCE)), Err(PdfError::PageFields));
    assert_eq!(author([page], base_options()?)?.page_count(), 1);
    Ok(())
}

#[test]
fn author_preserves_native_serialization_choices_without_postprocessing() -> Result<(), Failure> {
    let configuration = ConfigurationBuilder::new().with_version(PdfVersion::Pdf14).finish().map_err(PdfError::Configuration)?;
    let options = Options { serializer: Some(SerializeSettings { configuration, xmp_metadata: false, ..SerializeSettings::default() }), ..base_options()?.clone() };
    let authoring = author([simple_page(Size::new(120.0, 80.0), vec![])?], &options)?;
    let structure = authoring.structure()?;
    assert_eq!(structure.version, "1.4");
    assert!(!structure.catalog()?.has(b"Metadata"));
    Ok(())
}

#[rstest]
#[case::native_pdf14(Some(PdfVersion::Pdf14))]
#[case::archival_a1(None)]
fn measured_viewport_requires_16_and_can_be_authored_as_artwork(#[case] version: Option<PdfVersion>) -> Result<(), Failure> {
    let serializer = version
        .map(|version| {
            ConfigurationBuilder::new().with_version(version).finish().map(|configuration| SerializeSettings { configuration, ..SerializeSettings::default() }).map_err(PdfError::Configuration)
        })
        .transpose()?;
    let viewport = Viewport {
        boundary: None,
        placement: Placement::default(),
        scale: Scale { paper: NonZero::<u32>::MIN, model: NonZero::<u32>::MIN },
        layers: vec![filled_layer("Survey".into(), [(Rect::new(15.0, 20.0, 50.0, 60.0), [0.4; 3])])?],
    };
    let page = Page { viewports: vec![viewport], ..simple_page(Size::new(120.0, 90.0), vec![])? };
    let options = Options { standards: Standards { archival: version.is_none().then_some(Archival::A1_B), .. }, serializer, ..base_options()?.clone() };
    assert_matches!(author([&page], &options), Err(PdfError::ViewportVersion(PdfVersion::Pdf14)));
    let document = author([&page], &Options { measurement_unit: None, ..options })?;
    let pdf = document.structure()?;
    let id = pdf.page_iter().next().ok_or(Location::caller())?;
    assert!(!pdf.get_dictionary(id)?.has(b"VP"));
    Ok(())
}

#[test]
fn author_keeps_semantic_ids_in_the_page_stream_and_emits_supplied_page_boxes() -> Result<(), Failure> {
    let mut drawing = filled_layer("Decoration and illustrations".into(), [(Rect::new(10.0, 10.0, 60.0, 30.0), [0.4; 3])])?;
    drawing.elements.push(rect_fill(Rect::new(10.0, 35.0, 60.0, 65.0), [0.9, 0.1, 0.3])?);
    let viewport = Viewport {
        boundary: Some(Region::new(Rect::new(6.0, 6.0, 70.0, 60.0), FillRule::NonZero, TOLERANCE)?),
        placement: Placement::default(),
        scale: Scale { paper: NonZero::<u32>::MIN, model: NonZero::<u32>::MIN },
        layers: vec![drawing],
    };
    let page = Page { viewports: vec![viewport], ..simple_page(Size::new(120.0, 80.0), vec![])? };
    let alt = "Diagram of the second specimen";
    let options = Options {
        structure: vec![Structure::Group { tag: tagging::Tag::Figure(Some(alt.to_owned())).into(), children: vec![Structure::Element { page: 0, layer: 0, index: 1 }] }],
        page_settings: [(0, Paper { boxes: [(Boundary::Trim, geom::Rect::from_ltrb(5.0, 2.0, 113.0, 70.0))].into(), .. })].into(),
        ..base_options()?.clone()
    };
    let document = author([page], &options)?;
    let pdf = document.structure()?;
    let id = pdf.page_iter().next().ok_or(Location::caller())?;
    let sheet = pdf.get_dictionary(id)?;
    let trim = sheet.get(b"TrimBox")?.as_array()?.iter().map(Object::as_float_f64).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(trim, [5.0, 10.0, 113.0, 78.0]);

    let operations = Content::decode(&pdf.get_page_content(id))?.operations;
    let marked = operations
        .iter()
        .filter_map(|op| match op.operands.as_slice() {
            [_, Object::Dictionary(properties), ..] if properties.has(b"MCID") => Some(properties.get(b"MCID")),
            _ => None,
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(marked, [&Object::Integer(0)]);
    assert!(operations.iter().any(|op| op.operator == "BMC" && op.operands == [Object::Name(b"Artifact".to_vec())]));
    assert_eq!(
        pdf.objects
            .values()
            .filter_map(|object| match object {
                Object::Dictionary(dict) if has_name(dict, b"S", b"Figure") => Some(dict.get(b"Alt").and_then(decode_text_string)),
                _ => None,
            })
            .collect::<Result<Vec<_>, _>>()?,
        [alt]
    );
    assert_eq!(rasm_pdf::layers::groups(&document)?.len(), 1);
    Ok(())
}

#[test]
fn author_binds_the_link_annotation_to_caller_defined_structure() -> Result<(), Failure> {
    let area = Rect::new(10.0, 10.0, 60.0, 30.0);
    let page = Page {
        links: vec![Link { area, destination: Destination::Uri(Arc::from("https://example.invalid/share")) }],
        ..simple_page(Size::new(100.0, 100.0), vec![filled_layer("Call to action".into(), [(area, [0.1, 0.4, 0.7])])?])?
    };
    let description = "Read the inspection schedule";
    let options = Options {
        structure: vec![Structure::Group {
            tag: tagging::Tag::Link.into(),
            children: vec![Structure::Element { page: 0, layer: 0, index: 0 }, Structure::Link { page: 0, index: 0, description: description.to_owned() }],
        }],
        ..base_options()?.clone()
    };
    let authored = author([page], &options)?;
    let pdf = authored.structure()?;
    let identifier = pdf.page_iter().next().ok_or(Location::caller())?;
    let annotations = pdf.get_page_annotations(identifier)?;
    let [link] = annotations.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(decode_text_string(link.get(b"Contents")?)?, description);
    let parent = link.get(b"StructParent")?;
    let tree = pdf.catalog()?.get_deref(b"StructTreeRoot", pdf)?.as_dict()?;
    let indices = tree.get_deref(b"ParentTree", pdf)?.as_dict()?.get_deref(b"Nums", pdf)?.as_array()?;
    let owner = indices.as_chunks::<2>().0.iter().find_map(|[key, group]| (key == parent).then_some(group)).ok_or(Location::caller())?;
    assert!(has_name(pdf.get_dictionary(owner.as_reference()?)?, b"S", b"Link"));
    Ok(())
}

#[rstest]
#[case::absent(7)]
#[case::empty_text(0)]
fn author_reports_structure_references_without_painted_content(#[case] index: usize) -> Result<(), Failure> {
    let empty =
        Element::Text { text: Text { content: Arc::from(""), family: "serif".into(), size: TOLERANCE, placement: Placement::default(), .. }, color: Color::Srgb(OpaqueColor::new([0.0; 3])), .. };
    let page = simple_page(Size::new(120.0, 80.0), vec![Layer { name: Arc::from("Text"), elements: vec![empty], .. }])?;
    let options = Options { structure: vec![Structure::Group { tag: tagging::Tag::P.into(), children: vec![Structure::Element { page: 0, layer: 0, index }] }], ..base_options()?.clone() };
    assert_matches!(author([page], &options), Err(PdfError::Tag(TagError::Content { page: 0, layer: Some(0), index: missing, duplicate: false })) if missing == index);
    Ok(())
}

#[test]
fn author_preserves_link_destinations_and_attachment_bytes() -> Result<(), Failure> {
    let page_one = Page {
        links: vec![Link { area: Rect::new(10.0, 10.0, 40.0, 25.0), destination: Destination::Uri(Arc::from("https://example.invalid")) }, Link {
            area: Rect::new(50.0, 10.0, 80.0, 25.0),
            destination: Destination::Page { index: 1, area: None },
        }],
        ..simple_page(Size::new(200.0, 150.0), vec![])?
    };
    let page_two = simple_page(Size::new(90.0, 130.0), vec![filled_layer("Second".into(), [(Rect::new(20.0, 20.0, 60.0, 60.0), [0.2, 0.7, 0.3])])?])?;
    let options = Options { attachments: vec![attachment("spec.txt", b"attachment-body")], ..base_options()?.clone() };
    let document = author([page_one, page_two], &options)?;
    let pdf = document.structure()?;
    let pages = pdf.page_iter().collect::<Vec<_>>();
    assert_eq!(pages.len(), 2);
    assert_eq!(document.as_ref().pages().iter().map(hayro_syntax::page::Page::render_dimensions).collect::<Vec<_>>(), vec![(200.0, 150.0), (90.0, 130.0)]);

    let annotations = pdf.get_page_annotations(pages[0])?;
    assert_eq!(annotations.len(), 2);
    let action = annotations
        .iter()
        .filter(|annotation| annotation.has(b"A"))
        .map(|annotation| annotation.get_deref(b"A", pdf)?.as_dict())
        .collect::<Result<Vec<_>, _>>()?
        .into_iter()
        .find(|action| has_name(action, b"S", b"URI"))
        .ok_or(Location::caller())?;
    assert_eq!(decode_text_string(action.get(b"URI")?)?, "https://example.invalid");
    let destination = annotations.iter().find(|annotation| annotation.has(b"Dest")).ok_or(Location::caller())?.get_deref(b"Dest", pdf)?.as_array()?;
    assert_eq!(destination[0].as_reference()?, pages[1]);

    let file = pdf
        .objects
        .values()
        .find_map(|object| match object {
            Object::Dictionary(dict) if dict.has_type(b"Filespec") => Some(dict),
            _ => None,
        })
        .ok_or(Location::caller())?;
    assert_eq!(decode_text_string(file.get(b"UF").or_else(|_| file.get(b"F"))?)?, "spec.txt");
    let stream = file.get_deref(b"EF", pdf)?.as_dict()?.get_deref(b"F", pdf)?.as_stream()?;
    assert_eq!(stream.get_plain_content()?, b"attachment-body");
    assert_eq!(stream.dict.get(b"Subtype")?.as_name()?, b"text/plain");
    Ok(())
}

#[test]
fn author_refuses_duplicate_attachment_path() -> Result<(), Failure> {
    let options = Options { attachments: vec![attachment("dup.txt", b"a"), attachment("dup.txt", b"b")], ..base_options()?.clone() };
    assert_matches!(author([simple_page(Size::new(100.0, 100.0), vec![])?], &options), Err(PdfError::Named { name, refusal: Refusal::Attachment }) if name.as_ref() == "dup.txt");
    Ok(())
}

#[test]
fn author_refuses_link_to_absent_page() -> Result<(), Failure> {
    let page = Page { links: vec![Link { area: Rect::new(0.0, 0.0, 10.0, 10.0), destination: Destination::Page { index: 5, area: None } }], ..simple_page(Size::new(100.0, 100.0), vec![])? };
    assert_matches!(
        author([page], base_options()?),
        Err(PdfError::Refused(errors)) if matches!(errors.first(), (Subject::Page(0), PdfError::Page { index: 5, count: 1 }))
    );
    Ok(())
}

#[test]
fn author_refuses_unrepresentable_negative_creation_year() -> Result<(), Failure> {
    let options = Options { created: Some("-000005-01-01T00:00:00Z".parse()?), ..base_options()?.clone() };
    assert_matches!(author([simple_page(Size::new(100.0, 100.0), vec![])?], &options), Err(PdfError::Year(-5)));
    Ok(())
}

// --- [SCANS]

#[test]
fn placed_tiff_uses_drawing_geometry_without_a_physical_resolution() -> Result<(), Failure> {
    let mut buffer = Cursor::new(Vec::new());
    let pixels = [0, 127, 255, 64];
    TiffEncoder::new(&mut buffer)?.write_image::<Gray8>(2, 2, &pixels)?;
    let placed = Element::Placed { content: rasm_drawing::Content::Raster(buffer.into_inner().into()), placement: Placement::try_new(Affine::scale(40.0).then_translate(Vec2::new(12.0, 12.0)))?, .. };
    let drawing = Layer { name: Arc::from("Samples"), elements: vec![placed], .. };
    let document = author([simple_page(Size::new(80.0, 80.0), vec![drawing])?], base_options()?)?;
    let image = document
        .structure()?
        .objects
        .values()
        .find_map(|object| match object {
            Object::Stream(stream) if has_name(&stream.dict, b"Subtype", b"Image") => Some(stream),
            _ => None,
        })
        .ok_or(Location::caller())?;
    assert_eq!(image.get_plain_content()?, pixels);
    Ok(())
}

#[test]
fn scan_preserves_multi_frame_tiff_physical_extent_sample_depth_and_pixels() -> Result<(), Failure> {
    let mut buffer = Cursor::new(Vec::new());
    let mut encoder = TiffEncoder::new(&mut buffer)?;
    write_planes(&mut encoder, [5, 2], 1, PhotometricInterpretation::BlackIsZero, &[&[0b1010_1000, 0b0101_0000]])?;
    write_planes(&mut encoder, [3, 1], 8, PhotometricInterpretation::RGB, &[&[150, 0, 20], &[90, 95, 40], &[55, 210, 60]])?;
    let gray = vec![128_u8; 24];
    let rgb = [200_u8, 100, 50].repeat(24);
    let rgb16 = [30_000_u16, 1024, 60_000].repeat(6);
    let cmyk = [51_u8, 102, 153, 204].repeat(8);
    write_frame::<Gray8>(&mut encoder, [6, 4], 72, &gray)?;
    write_frame::<RGB8>(&mut encoder, [4, 6], 36, &rgb)?;
    write_frame::<RGB16>(&mut encoder, [2, 3], 144, &rgb16)?;
    write_frame::<CMYK8>(&mut encoder, [4, 2], 72, &cmyk)?;

    let document = scan(&buffer.into_inner(), base_options()?)?;
    let dimensions = document.as_ref().pages().iter().flat_map(|page| <[_; 2]>::from(page.render_dimensions())).collect::<Vec<_>>();
    approx::assert_abs_diff_eq!(dimensions.as_slice(), &[5.0, 2.0, 3.0, 1.0, 6.0, 4.0, 8.0, 12.0, 1.0, 1.5, 4.0, 2.0][..], epsilon = 1.0e-5);

    let expected = [
        (5, 2, 8, vec![255, 0, 255, 0, 255, 0, 255, 0, 255, 0]),
        (3, 1, 8, vec![150, 90, 55, 0, 95, 210, 20, 40, 60]),
        (6, 4, 8, gray),
        (4, 6, 8, rgb),
        (2, 3, 16, rgb16.into_iter().flat_map(u16::to_be_bytes).collect()),
        (4, 2, 8, cmyk),
    ];
    let pdf = lopdf::Document::load_mem(document.bytes())?;
    let embedded = pdf
        .page_iter()
        .map(|id| {
            let images = pdf.get_page_images(id)?;
            let [image] = images.as_array::<1>().ok_or(Location::caller())?;
            Ok((image.width, image.height, image.bits_per_component.ok_or(Location::caller())?, pdf.get_object(image.id)?.as_stream()?.get_plain_content()?))
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    assert_eq!(embedded, expected);
    Ok(())
}

#[test]
fn scan_refuses_tagged_standard_without_tag_tree() -> Result<(), Failure> {
    let mut buffer = Cursor::new(Vec::new());
    TiffEncoder::new(&mut buffer)?.write_image::<Gray8>(2, 2, &[128_u8; 4])?;
    let base = base_options()?.clone();
    let options = Options { standards: Standards { accessibility: Some(Accessibility::UA1), .. }, metadata: base.metadata.language("en".to_owned()), ..base };
    assert_matches!(scan(&buffer.into_inner(), &options).err(), Some(PdfError::Writer(KrillaError::Validation(errors))) if matches!(&errors, [(ValidationError::MissingTagging, _)]));
    Ok(())
}

#[test]
fn scan_associates_the_original_raster_with_a_caller_description() -> Result<(), Failure> {
    let mut buffer = Cursor::new(Vec::new());
    write_frame::<Gray8>(&mut TiffEncoder::new(&mut buffer)?, [2, 2], 72, &[0, 127, 255, 64])?;
    let alt = "Four samples read left to right with increasing contrast across the first three";
    let base = base_options()?.clone();
    let options = Options {
        standards: Standards { accessibility: Some(Accessibility::UA1), .. },
        metadata: base.metadata.language("en".to_owned()),
        structure: vec![Structure::Group { tag: tagging::Tag::Figure(Some(alt.to_owned())).into(), children: vec![Structure::Element { page: 0, layer: 0, index: 0 }] }],
        ..base
    };
    let document = scan(&buffer.into_inner(), &options)?;
    let pdf = document.structure()?;
    let page = pdf.page_iter().next().ok_or(Location::caller())?;
    let images = pdf.get_page_images(page)?;
    let [image] = images.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(pdf.get_object(image.id)?.as_stream()?.get_plain_content()?, [0, 127, 255, 64]);
    let figure = pdf
        .objects
        .values()
        .find_map(|object| match object {
            Object::Dictionary(dict) if has_name(dict, b"S", b"Figure") => Some(dict),
            _ => None,
        })
        .ok_or(Location::caller())?;
    assert_eq!(decode_text_string(figure.get(b"Alt")?)?, alt);
    assert_eq!(figure.get(b"Pg")?.as_reference()?, page);
    Ok(())
}
