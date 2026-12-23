use core::assert_matches;
use core::panic::Location;
use std::io::Cursor;
use std::sync::Arc;

use color::{OpaqueColor, Srgb};
use krilla::configure::{Accessibility, ValidationError};
use krilla::embed::{AssociationKind, EmbeddedFile, MimeType};
use krilla::error::KrillaError;
use kurbo::{Affine, Line, Rect, Shape as _, Size, Vec2};
use linebender_resource_handle::{Blob, FontData};
use linesweeper::FillRule;
use lopdf::content::Content;
use lopdf::{Object, decode_text_string};
use nonempty_collections::nev;
use rasm_drawing::pages::{Destination, Layer, Link, Page};
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::{Alignment, Dashes, Linetype, Pen};
use rasm_drawing::text::{Glyph, GlyphRun, Text};
use rasm_drawing::{Cmyk, Color, Element, LineworkError, Path, Placement, Side, Target};
use rasm_pdf::authoring::standards::Standards;
use rasm_pdf::authoring::{Options, author, scan};
use rasm_pdf::proofs::render;
use rasm_pdf::{PdfError, Refusal, Subject};
use rstest::rstest;
use skrifa::instance::{self, LocationRef};
use skrifa::{FontRef, MetadataProvider as _};
use strict_num::NormalizedF64;
use tiff::encoder::colortype::{CMYK8, ColorType, Gray8, RGB8, RGB16};
use tiff::encoder::{Rational, TiffEncoder, TiffValue};
use tiff::tags::{PhotometricInterpretation, ResolutionUnit, Tag};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::errors::Failure;
use crate::fixtures::{TOLERANCE, base_options, filled_layer, has_name, raster, simple_page};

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

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PAGE_CONTENT]

#[rstest]
#[case::keep_inside(Side::Inside, [[255; 4], [0, 0, 0, 255], [255; 4]])]
#[case::keep_outside(Side::Outside, [[0, 0, 0, 255], [255; 4], [0, 0, 0, 255]])]
fn authored_clip_only_paints_retained_side(#[case] keep: Side, #[case] expected: [[u8; 4]; 3]) -> Result<(), Failure> {
    let pen = Pen { width: as_const!(PositiveFinite, 4.0), color: Color::Srgb(OpaqueColor::new([0.0; 3])), .. };
    let clipped =
        Element::Clip { region: Region::new(Rect::new(30.0, 30.0, 70.0, 70.0), FillRule::NonZero, TOLERANCE)?, keep, elements: vec![stroke(Line::new((0.0, 0.0), (100.0, 100.0)), pen, None)?].into() };
    let page = simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("Clipped"), elements: vec![clipped], .. }])?;
    let pdf = author([page], base_options()?)?;
    let image = render(&pdf, 0, &raster(72.0)?)?;
    assert_eq!([(10, 10), (50, 50), (83, 83)].map(|(x, y)| image.get_pixel(x, y).0), expected);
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
fn unshaped_text_reports_element_location_and_source_text() -> Result<(), Failure> {
    let unshaped = Element::Text {
        text: Text { content: Arc::from("raw-text"), family: "sans-serif".into(), size: StrictlyPositiveFinite::new(12.0)?, placement: Placement::default(), .. },
        color: Color::Srgb(OpaqueColor::<Srgb>::new([0.0, 0.0, 0.0])),
        ..
    };
    let page = simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("TextLayer"), elements: vec![unshaped], .. }])?;
    let subject = Subject::Element { page: 0, layer: Arc::from("TextLayer"), index: 0 };
    assert_matches!(author([page], base_options()?).err(), Some(PdfError::Refused(errors)) if
        matches!(errors.first(), (found, PdfError::Named { name, refusal: Refusal::Unshaped }) if found == &subject && name.as_ref() == "raw-text"));
    Ok(())
}

// --- [DOCUMENT_STRUCTURE]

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
    let options = Options { created: "-000005-01-01T00:00:00Z[UTC]".parse()?, ..base_options()?.clone() };
    assert_matches!(author([simple_page(Size::new(100.0, 100.0), vec![])?], &options), Err(PdfError::Year(-5)));
    Ok(())
}

// --- [SCANS]

#[test]
fn scan_preserves_multi_frame_tiff_physical_extent_sample_depth_and_pixels() -> Result<(), Failure> {
    let mut buffer = Cursor::new(Vec::new());
    let mut encoder = TiffEncoder::new(&mut buffer)?;
    let mut packed = encoder.image_directory()?;
    let offset = u32::try_from(packed.write_data(&[0b1010_1000_u8, 0b0101_0000][..])?)?;
    packed.write_tag(Tag::ImageWidth, 5_u32)?;
    packed.write_tag(Tag::ImageLength, 2_u32)?;
    packed.write_tag(Tag::BitsPerSample, 1_u16)?;
    packed.write_tag(Tag::PhotometricInterpretation, PhotometricInterpretation::BlackIsZero.to_u16())?;
    packed.write_tag(Tag::SamplesPerPixel, 1_u16)?;
    packed.write_tag(Tag::RowsPerStrip, 2_u32)?;
    packed.write_tag(Tag::StripOffsets, offset)?;
    packed.write_tag(Tag::StripByteCounts, 2_u32)?;
    packed.write_tag(Tag::ResolutionUnit, ResolutionUnit::Inch.to_u16())?;
    packed.write_tag(Tag::XResolution, Rational { n: 72, d: 1 })?;
    packed.write_tag(Tag::YResolution, Rational { n: 72, d: 1 })?;
    packed.finish()?;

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
    approx::assert_abs_diff_eq!(dimensions.as_slice(), &[5.0, 2.0, 6.0, 4.0, 8.0, 12.0, 1.0, 1.5, 4.0, 2.0][..], epsilon = 1.0e-5);

    let expected = [(5, 2, 8, vec![255, 0, 255, 0, 255, 0, 255, 0, 255, 0]), (6, 4, 8, gray), (4, 6, 8, rgb), (2, 3, 16, rgb16.into_iter().flat_map(u16::to_be_bytes).collect()), (4, 2, 8, cmyk)];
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
