use std::assert_matches;
use std::f64::consts::FRAC_PI_4;
use std::io::Cursor;
use std::sync::Arc;

use acadrust::entities::{AttachmentPoint, EntityType, MText, Text, TextHorizontalAlignment, TextVerticalAlignment};
use acadrust::{Color, DwgReadOptions, Vector3};
use approx::assert_abs_diff_eq;
use kurbo::Affine;
use parlance::{FontFamily, FontFamilyName, GenericFamily};
use rasm_drawing::{Anchor, Baseline, Element, FontStyle, FontWeight, Span};
use rasm_dwg::linework::{drawing, layers};
use rasm_dwg::{CadError, Format, Reading, Refusal, Unit, read, write};
use rstest::rstest;
use strict_num::NormalizedF64;

use crate::{Failure, authoring, mm_doc, mm_unit, placement, projection, tol, visible_layer};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn assert_affine_close(got: Affine, want: Affine, eps: f64) {
    for (g, w) in got.as_coeffs().into_iter().zip(want.as_coeffs()) {
        assert_abs_diff_eq!(g, w, epsilon = eps);
    }
}

#[rstest]
#[case::diameter("%%c100", "Ø100")]
#[case::degree("90%%d", "90°")]
#[case::plus_minus("%%p0.5", "±0.5")]
fn single_line_text_decodes_autocad_control_escapes(#[case] raw: &str, #[case] want: &str) -> Result<(), Failure> {
    let mut doc = mm_doc();
    doc.add_entity(EntityType::Text(Text { value: raw.to_owned(), height: 2.5, ..Text::new() }))?;
    let (_, out) = layers(&mut doc, &projection()?)?;
    let content = out
        .into_iter()
        .flat_map(|l| l.elements)
        .find_map(|el| match el {
            Element::Text { text, .. } => Some(text.content),
            _ => None,
        })
        .ok_or(Failure::Missing("text element"))?;
    assert_eq!(&*content, want, "`{raw}`");
    Ok(())
}

#[rstest]
#[case::zero_height(0.0)]
#[case::negative_height(-2.0)]
fn text_with_non_positive_height_and_no_style_height_is_refused(#[case] height: f64) -> Result<(), Failure> {
    let mut doc = mm_doc();
    doc.add_entity(EntityType::Text(Text { value: "Hi".to_owned(), height, ..Text::new() }))?;
    let got = layers(&mut doc, &projection()?);
    assert_matches!(got, Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Height, .. }), "height {height}");
    Ok(())
}

#[test]
fn mtext_extracts_paragraphs_spans_and_background_mask() -> Result<(), Failure> {
    let mut doc = mm_doc();
    let mtext = MText {
        value: r"Normal \P{\fArial|b1|i1;BoldItalic}".to_owned(),
        height: 3.0,
        rectangle_width: 40.0,
        extents_width: 30.0,
        extents_height: 10.0,
        attachment_point: AttachmentPoint::MiddleCenter,
        background_fill_flags: 1,
        background_color: Color::from_rgb(255, 255, 0),
        background_scale: 1.5,
        ..MText::new()
    };
    doc.add_entity(EntityType::MText(Box::new(mtext)))?;
    let (_, out) = layers(&mut doc, &projection()?)?;
    let elements: Vec<_> = out.into_iter().flat_map(|l| l.elements).collect();
    assert_eq!(elements.len(), 2, "background mask fill + text");
    assert_matches!(elements[0], Element::Fill { .. });
    let Element::Text { text, .. } = &elements[1] else { return Err(Failure::Missing("mtext")) };
    assert_eq!(&*text.content, "Normal \nBoldItalic");
    assert_eq!(text.anchor, Anchor::Middle);
    assert_eq!(text.baseline, Baseline::Middle);
    assert_eq!(text.spans.len(), 1);
    assert_eq!(text.spans[0].style, Some(FontStyle::Italic));
    assert!(text.spans[0].weight.is_some());
    Ok(())
}

#[rstest]
#[case::mirrored_x_with_slant(Affine::translate((10.0, 20.0)) * Affine::rotate(0.4) * Affine::scale_non_uniform(-1.0, 1.0) * Affine::skew(0.3, 0.0) * Affine::FLIP_Y)]
#[case::mirrored_y_with_slant(Affine::translate((5.0, -3.0)) * Affine::rotate(-0.6) * Affine::scale_non_uniform(1.0, -1.0) * Affine::skew(0.25, 0.0) * Affine::FLIP_Y)]
fn mirrored_single_line_text_roundtrips_placement_and_slant(#[case] target_affine: Affine) -> Result<(), Failure> {
    let elem = Element::Text {
        text: rasm_drawing::Text {
            content: Arc::from("Mirror"),
            family: FontFamily::Single(FontFamilyName::Generic(GenericFamily::SansSerif)),
            size: tol(4.0)?,
            placement: placement(target_affine)?,
            anchor: Anchor::Start,
            baseline: Baseline::Alphabetic,
            ..
        },
        color: rasm_drawing::Color::Srgb(color::OpaqueColor::BLACK),
        opacity: NormalizedF64::ONE,
    };
    let doc = drawing(vec![visible_layer("T", vec![elem])], mm_unit()?, &authoring(Unit::Millimeters)?)?;
    let mut bytes = Cursor::new(Vec::new());
    write(&doc, Format::Dxf, |_| false, &mut bytes)?;
    let mut reloaded = read(Cursor::new(bytes.into_inner()), Reading { options: DwgReadOptions::default(), .. })?.document;
    let (_, out) = layers(&mut reloaded, &projection()?)?;
    let got_text = out
        .into_iter()
        .flat_map(|l| l.elements)
        .find_map(|el| match el {
            Element::Text { text, .. } => Some(text),
            _ => None,
        })
        .ok_or(Failure::Missing("reloaded text"))?;
    assert_affine_close(*got_text.placement, target_affine, 1e-6);
    Ok(())
}

#[rstest]
#[case::rotated_mirrored_mtext(FRAC_PI_4)]
#[case::horizontal_mirrored_mtext(0.0)]
#[case::oblique_angle_mirrored_mtext(-0.7)]
fn mirrored_mtext_preserves_orientation_across_dxf_roundtrip(#[case] angle: f64) -> Result<(), Failure> {
    let target_affine = Affine::translate((15.0, 25.0)) * Affine::rotate(angle) * Affine::scale_non_uniform(-1.0, 1.0) * Affine::FLIP_Y;
    let elem = Element::Text {
        text: rasm_drawing::Text {
            content: Arc::from("Line 1\nLine 2"),
            family: FontFamily::Single(FontFamilyName::Generic(GenericFamily::SansSerif)),
            size: tol(5.0)?,
            placement: placement(target_affine)?,
            anchor: Anchor::Start,
            baseline: Baseline::Top,
            spans: vec![Span { range: (0..6).into(), weight: Some(FontWeight::try_new(700.0).map_err(|_| Failure::Missing("weight"))?), style: None, .. }],
            ..
        },
        color: rasm_drawing::Color::Srgb(color::OpaqueColor::BLACK),
        opacity: NormalizedF64::ONE,
    };
    let doc = drawing(vec![visible_layer("MT", vec![elem])], mm_unit()?, &authoring(Unit::Millimeters)?)?;
    let mut bytes = Cursor::new(Vec::new());
    write(&doc, Format::Dxf, |_| false, &mut bytes)?;
    let mut reloaded = read(Cursor::new(bytes.into_inner()), Reading { options: DwgReadOptions::default(), .. })?.document;
    let (_, out) = layers(&mut reloaded, &projection()?)?;
    let got_text = out
        .into_iter()
        .flat_map(|l| l.elements)
        .find_map(|el| match el {
            Element::Text { text, .. } => Some(text),
            _ => None,
        })
        .ok_or(Failure::Missing("reloaded mtext"))?;
    let expected = target_affine * Affine::translate((0.0, 5.0));
    assert_affine_close(*got_text.placement, expected, 1e-6);
    Ok(())
}

#[rstest]
#[case::aligned(TextHorizontalAlignment::Aligned, TextVerticalAlignment::Baseline, Anchor::Middle)]
#[case::right_middle(TextHorizontalAlignment::Right, TextVerticalAlignment::Middle, Anchor::End)]
#[case::middle(TextHorizontalAlignment::Middle, TextVerticalAlignment::Baseline, Anchor::Middle)]
fn text_alignment_modes_map_to_expected_anchor(#[case] horizontal: TextHorizontalAlignment, #[case] vertical: TextVerticalAlignment, #[case] want_anchor: Anchor) -> Result<(), Failure> {
    let mut doc = mm_doc();
    doc.add_entity(EntityType::Text(Text {
        value: "Aligned".to_owned(),
        insertion_point: Vector3::new(0.0, 0.0, 0.0),
        alignment_point: Some(Vector3::new(10.0, 0.0, 0.0)),
        height: 2.0,
        horizontal_alignment: horizontal,
        vertical_alignment: vertical,
        ..Text::new()
    }))?;
    let (_, out) = layers(&mut doc, &projection()?)?;
    let got = out
        .into_iter()
        .flat_map(|l| l.elements)
        .find_map(|el| match el {
            Element::Text { text, .. } => Some(text),
            _ => None,
        })
        .ok_or(Failure::Missing("aligned text"))?;
    assert_eq!(got.anchor, want_anchor);
    Ok(())
}
