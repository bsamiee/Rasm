use core::assert_matches;
use std::io::Cursor;
use std::sync::Arc;

use color::{OpaqueColor, Srgb};
use krilla::configure::{Accessibility, ValidationError};
use krilla::embed::{AssociationKind, EmbeddedFile, MimeType};
use krilla::error::KrillaError;
use kurbo::{Affine, Line, Point, Rect, Shape as _, Size, Vec2};
use linebender_resource_handle::{Blob, FontData};
use linesweeper::FillRule;
use lopdf::{Object, decode_text_string};
use nonempty_collections::nev;
use rasm_drawing::pages::{Destination, Layer, Link};
use rasm_drawing::{Alignment, Cmyk, Color, Dashes, Element, Glyph, GlyphRun, Linetype, Pen, Placement, Region, Side, Target, Text};
use rasm_pdf::{Options, PdfError, Raster, Refusal, Standards, Subject, author, render, scan};
use rstest::rstest;
use skrifa::instance::{self, LocationRef};
use skrifa::{FontRef, MetadataProvider as _};
use strict_num::NormalizedF64;
use tiff::encoder::colortype::{CMYK8, Gray8, RGB8, RGB16};
use tiff::encoder::{Rational, TiffEncoder};
use tiff::tags::{PhotometricInterpretation, ResolutionUnit, Tag};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::f64::LinearNumberDensity;
use uom::si::linear_number_density::per_inch;

use crate::{Failure, Missing, TOLERANCE, base_options, line_stroke, rect_fill, simple_page};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

#[test]
fn authored_glyph_clusters_preserve_unicode_text_in_independent_pdf_extraction() -> Result<(), Failure> {
    let (font, info) = typst_kit::fonts::embedded().find(|(_, info)| info.family == "Libertinus Serif").ok_or(Failure::Missing(Missing::LibertinusSerif))?;
    let face = FontRef::from_index(font.data().as_slice(), font.index())?;
    let text = "AéZ";
    let metrics = face.glyph_metrics(instance::Size::new(12.0), LocationRef::default());
    let charmap = face.charmap();
    let glyphs = text
        .char_indices()
        .map(|(start, character)| {
            let id = charmap.map(character).ok_or(Failure::Missing(Missing::Glyph))?;
            let width = metrics.advance_width(id).ok_or(Failure::Missing(Missing::GlyphAdvance))?;
            Ok(Glyph { id: id.to_u32(), cluster: (start..start + character.len_utf8()).into(), advance: Vec2::new(f64::from(width), 0.0), offset: Vec2::ZERO })
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    let run = GlyphRun {
        font: FontData::new(Blob::from(font.data().as_slice().to_vec()), font.index()),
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
    let pdf = author(nev![page], &base_options()?)?;
    let independent = pdf_oxide::PdfDocument::from_bytes(pdf.data().as_ref().to_vec())?;
    assert_eq!(independent.extract_text(0)?.trim(), text);
    Ok(())
}

#[test]
fn author_emits_cmyk_spot_color_and_dashes() -> Result<(), Failure> {
    let rect = Rect::new(10.0, 10.0, 90.0, 70.0);
    let region = Region::new(rect, FillRule::NonZero, TOLERANCE)?;
    let cmyk = Cmyk { cyan: 51, magenta: 102, yellow: 153, black: 204 };
    let dashes = Dashes::try_new(nev![4.0, 2.0])?;
    let dashed_stroke = Element::Stroke {
        path: rasm_drawing::Path::try_new(Line::new(Point::new(10.0, 10.0), Point::new(90.0, 10.0)).to_path(0.01)).map_err(rasm_drawing::LineworkError::from)?,
        pen: Pen { width: as_const!(PositiveFinite, 1.5), color: Color::Spot { name: Arc::from("Pantone-Test"), tint: 204, alternate: cmyk }, .. },
        linetype: Some(Linetype { dashes, alignment: Alignment::Center, target: Target::Model }),
    };
    let cmyk_fill = Element::Fill { region, color: Color::Cmyk(cmyk), opacity: NormalizedF64::new(0.75).ok_or(Failure::Missing(Missing::Opacity))? };
    let page = simple_page(Size::new(200.0, 150.0), vec![Layer { name: Arc::from("Art"), elements: vec![cmyk_fill, dashed_stroke], .. }])?;
    let document = author(nev![page], &base_options()?)?;
    let pdf = lopdf::Document::load_mem(document.data().as_ref())?;
    let forms = pdf
        .objects
        .values()
        .filter_map(|object| match object {
            Object::Stream(stream) => Some(stream),
            _ => None,
        })
        .filter(|stream| stream.dict.get(b"Subtype").and_then(Object::as_name).ok() == Some(b"Form"));
    let operations = forms.map(|form| lopdf::content::Content::decode(&form.get_plain_content()?)).try_collect::<Vec<_>>()?.into_iter().flat_map(|content| content.operations).collect::<Vec<_>>();
    let color = operations.iter().find(|op| op.operator == "k").ok_or(Failure::Missing(Missing::CmykFillOperator))?;
    let channels = color.operands.iter().map(Object::as_float_f64).try_collect::<Vec<_>>()?;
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
        .ok_or(Failure::Missing(Missing::FillOpacity))?;
    approx::assert_abs_diff_eq!(alpha, 0.75, epsilon = 1.0e-5);
    let dash = operations.iter().find(|op| op.operator == "d").ok_or(Failure::Missing(Missing::DashOperator))?;
    assert_eq!(dash.operands[0].as_array()?.iter().map(Object::as_float_f64).try_collect::<Vec<_>>()?, vec![4.0, 2.0]);
    let spot = pdf
        .objects
        .values()
        .filter_map(|object| match object {
            Object::Array(array) => Some(array),
            _ => None,
        })
        .find(|array| matches!(array.first(), Some(Object::Name(name)) if name == b"Separation"))
        .ok_or(Failure::Missing(Missing::SpotColorSpace))?;
    assert_eq!(spot[1].as_name()?, b"Pantone-Test");
    let tint = operations.iter().find(|op| op.operator == "SCN").ok_or(Failure::Missing(Missing::SpotTint))?;
    approx::assert_abs_diff_eq!(tint.operands[0].as_float_f64()?, 0.8, epsilon = 1.0e-5);
    Ok(())
}

#[rstest]
#[case::keep_inside(Side::Inside, [[255; 4], [0, 0, 0, 255], [255; 4]])]
#[case::keep_outside(Side::Outside, [[0, 0, 0, 255], [255; 4], [0, 0, 0, 255]])]
fn authored_clip_only_paints_retained_side(#[case] keep: Side, #[case] expected: [[u8; 4]; 3]) -> Result<(), Failure> {
    let clipped = Element::Clip {
        region: Region::new(Rect::new(30.0, 30.0, 70.0, 70.0), FillRule::NonZero, TOLERANCE)?,
        keep,
        elements: vec![line_stroke(Point::new(0.0, 0.0), Point::new(100.0, 100.0), 4.0, [0.0; 3])?].into(),
    };
    let page = simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("Clipped"), elements: vec![clipped], .. }])?;
    let pdf = author(nev![page], &base_options()?)?;
    let resolution = rasm_drawing::Resolution::try_new(LinearNumberDensity::new::<per_inch>(72.0))?;
    let image = render(&pdf, 0, &Raster { resolution, .. })?;
    assert_eq!([(10, 10), (50, 50), (83, 83)].map(|(x, y)| image.get_pixel(x, y).0), expected);
    Ok(())
}

#[test]
fn author_preserves_link_destinations_and_attachment_bytes() -> Result<(), Failure> {
    let page_one = rasm_drawing::pages::Page {
        links: vec![
            Link { area: Rect::new(10.0, 10.0, 40.0, 25.0), destination: Destination::Uri(Arc::from("https://example.invalid")) },
            Link { area: Rect::new(50.0, 10.0, 80.0, 25.0), destination: Destination::Page { index: 1, area: None } },
        ],
        ..simple_page(Size::new(200.0, 150.0), Vec::new())?
    };
    let page_two = simple_page(Size::new(90.0, 130.0), vec![Layer { name: Arc::from("Second"), elements: vec![rect_fill(Rect::new(20.0, 20.0, 60.0, 60.0), [0.2, 0.7, 0.3])?], .. }])?;
    let options = Options { attachments: vec![attachment("spec.txt", b"attachment-body")], ..base_options()? };
    let document = author(nev![page_one, page_two], &options)?;
    let pdf = lopdf::Document::load_mem(document.data().as_ref())?;
    let pages = pdf.page_iter().collect::<Vec<_>>();
    assert_eq!(pages.len(), 2);
    assert_eq!(document.pages().iter().map(hayro_syntax::page::Page::render_dimensions).collect::<Vec<_>>(), vec![(200.0, 150.0), (90.0, 130.0)]);
    let annotations = pdf.get_page_annotations(pages[0])?;
    assert_eq!(annotations.len(), 2);
    let action = annotations
        .iter()
        .filter(|annotation| annotation.has(b"A"))
        .map(|annotation| annotation.get_deref(b"A", &pdf)?.as_dict())
        .try_collect::<Vec<_>>()?
        .into_iter()
        .find(|action| action.get(b"S").and_then(Object::as_name).ok() == Some(b"URI"))
        .ok_or(Failure::Missing(Missing::UriLink))?;
    assert_eq!(decode_text_string(action.get(b"URI")?)?, "https://example.invalid");
    let destination = annotations.iter().find(|annotation| annotation.has(b"Dest")).ok_or(Failure::Missing(Missing::PageLink))?.get_deref(b"Dest", &pdf)?.as_array()?;
    assert_eq!(destination[0].as_reference()?, pages[1]);
    let file = pdf
        .objects
        .values()
        .filter_map(|object| match object {
            Object::Dictionary(dict) => Some(dict),
            _ => None,
        })
        .find(|dict| dict.get(b"Type").and_then(Object::as_name).ok() == Some(b"Filespec"))
        .ok_or(Failure::Missing(Missing::FileSpecification))?;
    assert_eq!(decode_text_string(file.get(b"UF").or_else(|_| file.get(b"F"))?)?, "spec.txt");
    let stream = file.get_deref(b"EF", &pdf)?.as_dict()?.get_deref(b"F", &pdf)?.as_stream()?;
    assert_eq!(stream.get_plain_content()?, b"attachment-body");
    assert_eq!(stream.dict.get(b"Subtype")?.as_name()?, b"text/plain");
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
    let errors = match author(nev![page], &base_options()?).err().ok_or(Failure::Missing(Missing::UnshapedTextRefusal))? {
        PdfError::Refused(errors) => Ok(errors),
        error => Err(error),
    }?;
    let (subject, error) = errors.first();
    assert_eq!(subject, &Subject::Element { page: 0, layer: Arc::from("TextLayer"), index: 0 });
    assert_matches!(error, PdfError::Named { name, refusal: Refusal::Unshaped } if name.as_ref() == "raw-text");
    Ok(())
}

#[test]
fn author_refuses_link_to_absent_page() -> Result<(), Failure> {
    let page = rasm_drawing::pages::Page {
        links: vec![Link { area: Rect::new(0.0, 0.0, 10.0, 10.0), destination: Destination::Page { index: 5, area: None } }],
        ..simple_page(Size::new(100.0, 100.0), Vec::new())?
    };
    assert_matches!(
        author(nev![page], &base_options()?),
        Err(PdfError::Refused(errors)) if matches!(errors.first(), (Subject::Page(0), PdfError::Page { index: 5, count: 1 }))
    );
    Ok(())
}

#[test]
fn author_refuses_duplicate_attachment_path() -> Result<(), Failure> {
    let options = Options { attachments: vec![attachment("dup.txt", b"a"), attachment("dup.txt", b"b")], ..base_options()? };
    assert_matches!(author(nev![simple_page(Size::new(100.0, 100.0), Vec::new())?], &options), Err(PdfError::Named { name, refusal: Refusal::Attachment }) if name.as_ref() == "dup.txt");
    Ok(())
}

#[test]
fn author_refuses_unrepresentable_negative_creation_year() -> Result<(), Failure> {
    let options = Options { created: "-000005-01-01T00:00:00Z[UTC]".parse()?, ..base_options()? };
    assert_matches!(author(nev![simple_page(Size::new(100.0, 100.0), Vec::new())?], &options), Err(PdfError::Year(-5)));
    Ok(())
}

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
    let mut gray = encoder.new_image::<Gray8>(6, 4)?;
    gray.resolution(ResolutionUnit::Inch, Rational { n: 72, d: 1 });
    gray.write_data(&[128_u8; 24])?;
    let mut rgb = encoder.new_image::<RGB8>(4, 6)?;
    rgb.resolution(ResolutionUnit::Inch, Rational { n: 36, d: 1 });
    rgb.write_data(&[200_u8, 100, 50].repeat(24))?;
    let mut rgb16 = encoder.new_image::<RGB16>(2, 3)?;
    rgb16.resolution(ResolutionUnit::Inch, Rational { n: 144, d: 1 });
    rgb16.write_data(&[30_000_u16, 1024, 60_000].repeat(6))?;
    let mut cmyk = encoder.new_image::<CMYK8>(4, 2)?;
    cmyk.resolution(ResolutionUnit::Inch, Rational { n: 72, d: 1 });
    cmyk.write_data(&[51_u8, 102, 153, 204].repeat(8))?;
    let document = scan(&buffer.into_inner(), &base_options()?)?;
    let dimensions = document.pages().iter().flat_map(|page| <[_; 2]>::from(page.render_dimensions())).collect::<Vec<_>>();
    approx::assert_abs_diff_eq!(dimensions.as_slice(), &[5.0, 2.0, 6.0, 4.0, 8.0, 12.0, 1.0, 1.5, 4.0, 2.0][..], epsilon = 1.0e-5);
    let expected = [
        (5, 2, 8, vec![255, 0, 255, 0, 255, 0, 255, 0, 255, 0]),
        (6, 4, 8, vec![128_u8; 24]),
        (4, 6, 8, [200_u8, 100, 50].repeat(24)),
        (2, 3, 16, [30_000_u16, 1024, 60_000].repeat(6).into_iter().flat_map(u16::to_be_bytes).collect()),
        (4, 2, 8, [51_u8, 102, 153, 204].repeat(8)),
    ];
    let pdf = lopdf::Document::load_mem(document.data().as_ref())?;
    let embedded = pdf
        .page_iter()
        .map(|id| {
            let images = pdf.get_page_images(id)?;
            let [image] = images.as_array::<1>().ok_or(Failure::Missing(Missing::OneImageOnScannedPage))?;
            Ok((image.width, image.height, image.bits_per_component.ok_or(Failure::Missing(Missing::SampleDepth))?, pdf.get_object(image.id)?.as_stream()?.get_plain_content()?))
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    assert_eq!(embedded, expected);
    Ok(())
}

#[test]
fn scan_refuses_tagged_standard_without_tag_tree() -> Result<(), Failure> {
    let mut buffer = Cursor::new(Vec::new());
    TiffEncoder::new(&mut buffer)?.write_image::<Gray8>(2, 2, &[128_u8; 4])?;
    let base = base_options()?;
    let options = Options { standards: Standards { accessibility: Some(Accessibility::UA1), .. }, metadata: base.metadata.language("en".to_owned()), ..base };
    let errors = match scan(&buffer.into_inner(), &options).err().ok_or(Failure::Missing(Missing::TaggingValidation))? {
        PdfError::Writer(KrillaError::Validation(errors)) => Ok(errors),
        error => Err(error),
    }?;
    assert_matches!(&errors, [(ValidationError::MissingTagging, _)]);
    Ok(())
}
