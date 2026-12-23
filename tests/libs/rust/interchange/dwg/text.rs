use core::f64::consts::FRAC_PI_4;
use core::panic::Location;
use std::assert_matches;
use std::sync::Arc;

use acadrust::entities::{AttachmentPoint, EntityType, MText, Text, TextHorizontalAlignment, TextVerticalAlignment};
use acadrust::{CadDocument, Color, Vector3};
use approx::assert_abs_diff_eq;
use kurbo::{Affine, Point, Rect, Shape as _};
use parlance::{FontFamily, FontFamilyName, GenericFamily};
use rasm_drawing::text::{Anchor, Baseline, FontStyle, FontWeight, Span};
use rasm_drawing::{Element, Placement};
use rasm_dwg::{CadError, Format, Refusal};
use rstest::rstest;
use strict_num::NormalizedF64;
use typed_floats::as_const;

use crate::io::roundtrip;
use crate::{AUTHORING, Failure, PROJECTION, drawing, exact_count, mm_unit, projected_elements, visible_layer};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn projected_text(document: &mut CadDocument) -> Result<rasm_drawing::text::Text, Failure> {
    projected_elements(document, &PROJECTION)?
        .find_map(|element| match element {
            Element::Text { text, .. } => Some(text),
            Element::Stroke { .. } | Element::Fill { .. } | Element::Hatch { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
        })
        .ok_or(Failure::Missing(Location::caller()))
}

#[track_caller]
fn assert_affine_close(got: Affine, want: Affine, eps: f64) {
    assert_abs_diff_eq!(got.as_coeffs(), want.as_coeffs(), epsilon = eps);
}

fn dxf_text_roundtrip(text: rasm_drawing::text::Text) -> Result<CadDocument, Failure> {
    let element = Element::Text { text, color: rasm_drawing::Color::Srgb(color::OpaqueColor::BLACK), opacity: NormalizedF64::ONE };
    let document = AUTHORING.author_layers(vec![visible_layer("Text", vec![element])], mm_unit()?)?;
    roundtrip(Format::Dxf, &document).map_err(Into::into)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SINGLE_LINE_TEXT]

#[rstest]
#[case::diameter("%%c100", "Ø100")]
#[case::degree("90%%d", "90°")]
#[case::plus_minus("%%p0.5", "±0.5")]
fn single_line_text_decodes_autocad_control_escapes(#[case] raw: &str, #[case] want: &str) -> Result<(), Failure> {
    let mut doc = drawing(EntityType::Text(Text { value: raw.to_owned(), height: 2.5, ..Text::new() }))?;
    assert_eq!(projected_text(&mut doc)?.content.as_ref(), want, "`{raw}`");
    Ok(())
}

#[rstest]
#[case::left_baseline(TextHorizontalAlignment::Left, TextVerticalAlignment::Baseline, Anchor::Start, Baseline::Alphabetic, Point::new(0.0, 0.0))]
#[case::aligned(TextHorizontalAlignment::Aligned, TextVerticalAlignment::Baseline, Anchor::Middle, Baseline::Alphabetic, Point::new(5.0, 0.0))]
#[case::fit(TextHorizontalAlignment::Fit, TextVerticalAlignment::Baseline, Anchor::Middle, Baseline::Alphabetic, Point::new(5.0, 0.0))]
#[case::center_bottom(TextHorizontalAlignment::Center, TextVerticalAlignment::Bottom, Anchor::Middle, Baseline::Bottom, Point::new(10.0, 0.0))]
#[case::right_middle(TextHorizontalAlignment::Right, TextVerticalAlignment::Middle, Anchor::End, Baseline::Middle, Point::new(10.0, 0.0))]
#[case::right_top(TextHorizontalAlignment::Right, TextVerticalAlignment::Top, Anchor::End, Baseline::Alphabetic, Point::new(10.0, -2.0))]
#[case::middle(TextHorizontalAlignment::Middle, TextVerticalAlignment::Baseline, Anchor::Middle, Baseline::Middle, Point::new(10.0, 0.0))]
fn text_alignment_modes_map_to_expected_anchor(
    #[case] horizontal: TextHorizontalAlignment,
    #[case] vertical: TextVerticalAlignment,
    #[case] want_anchor: Anchor,
    #[case] want_baseline: Baseline,
    #[case] origin: Point,
) -> Result<(), Failure> {
    let mut doc = drawing(EntityType::Text(Text {
        value: "Aligned".to_owned(),
        insertion_point: Vector3::new(0.0, 0.0, 0.0),
        alignment_point: Some(Vector3::new(10.0, 0.0, 0.0)),
        height: 2.0,
        horizontal_alignment: horizontal,
        vertical_alignment: vertical,
        ..Text::new()
    }))?;
    let got = projected_text(&mut doc)?;
    assert_eq!(got.anchor, want_anchor);
    assert_eq!(got.baseline, want_baseline);
    assert_eq!(*got.placement * Point::ORIGIN, origin);
    Ok(())
}

#[rstest]
#[case::normal(0, Affine::new([1.0, 0.0, -1.0, -1.0, 3.0, 7.0]))]
#[case::backwards(2, Affine::new([-1.0, 0.0, 1.0, -1.0, 3.0, 7.0]))]
#[case::upside_down(4, Affine::new([1.0, 0.0, -1.0, 1.0, 3.0, 7.0]))]
#[case::both(6, Affine::new([-1.0, 0.0, 1.0, 1.0, 3.0, 7.0]))]
fn text_generation_flags_reflect_the_slanted_glyph_plane(#[case] flags: i16, #[case] expected: Affine) -> Result<(), Failure> {
    let entity = Text { value: "Slant".to_owned(), insertion_point: Vector3::new(3.0, 7.0, 0.0), height: 3.0, oblique_angle: FRAC_PI_4, generation_flags: flags, ..Text::new() };
    let mut doc = drawing(EntityType::Text(entity))?;
    assert_affine_close(*projected_text(&mut doc)?.placement, expected, 1.0e-12);
    Ok(())
}

#[rstest]
#[case::zero_height(0.0)]
#[case::negative_height(-2.0)]
fn text_with_non_positive_height_and_no_style_height_is_refused(#[case] height: f64) -> Result<(), Failure> {
    let mut doc = drawing(EntityType::Text(Text { value: "Hi".to_owned(), height, ..Text::new() }))?;
    let got = PROJECTION.layers(&mut doc);
    assert_matches!(got, Err(errors) if matches!(errors.first(), CadError::Refused { reason: Refusal::Height, .. }), "height {height}");
    Ok(())
}

// --- [MULTILINE_TEXT]

#[rstest]
#[case::top_left(AttachmentPoint::TopLeft, Anchor::Start, Baseline::Alphabetic, 5.0)]
#[case::top_center(AttachmentPoint::TopCenter, Anchor::Middle, Baseline::Alphabetic, 5.0)]
#[case::top_right(AttachmentPoint::TopRight, Anchor::End, Baseline::Alphabetic, 5.0)]
#[case::middle_left(AttachmentPoint::MiddleLeft, Anchor::Start, Baseline::Middle, 7.0)]
#[case::middle_center(AttachmentPoint::MiddleCenter, Anchor::Middle, Baseline::Middle, 7.0)]
#[case::middle_right(AttachmentPoint::MiddleRight, Anchor::End, Baseline::Middle, 7.0)]
#[case::bottom_left(AttachmentPoint::BottomLeft, Anchor::Start, Baseline::Bottom, 7.0)]
#[case::bottom_center(AttachmentPoint::BottomCenter, Anchor::Middle, Baseline::Bottom, 7.0)]
#[case::bottom_right(AttachmentPoint::BottomRight, Anchor::End, Baseline::Bottom, 7.0)]
fn mtext_attachments_and_control_escapes(#[case] attachment_point: AttachmentPoint, #[case] anchor: Anchor, #[case] baseline: Baseline, #[case] y: f64) -> Result<(), Failure> {
    let mut doc = drawing(EntityType::MText(Box::new(MText { value: "%%c20 %%p1 %%d".to_owned(), height: 2.0, insertion_point: Vector3::new(3.0, 7.0, 0.0), attachment_point, ..MText::new() })))?;
    let text = projected_text(&mut doc)?;
    assert_eq!((text.anchor, text.baseline), (anchor, baseline));
    assert_eq!(*text.placement * Point::ORIGIN, Point::new(3.0, y));
    assert_eq!(text.content.as_ref(), "Ø20 ±1 °");
    Ok(())
}

#[test]
fn mtext_extracts_paragraphs_spans_and_background_mask() -> Result<(), Failure> {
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
    let mut doc = drawing(EntityType::MText(Box::new(mtext)))?;
    let (region, color, opacity, text) = match exact_count(projected_elements(&mut doc, &PROJECTION)?)? {
        [Element::Fill { region, color, opacity }, Element::Text { text, .. }] => Ok((region, color, opacity, text)),
        _ => Err(Location::caller()),
    }?;
    assert_eq!(color, rasm_drawing::Color::Srgb(color::OpaqueColor::from_rgb8(255, 255, 0)));
    assert_eq!(opacity, NormalizedF64::ONE);
    let bounds = region.bounding_box();
    assert_eq!(bounds, Rect::new(-21.5, -6.5, 21.5, 6.5));
    assert_abs_diff_eq!(region.area(), 43.0 * 13.0, epsilon = 1.0e-7);
    assert_eq!(&*text.content, "Normal \nBoldItalic");
    assert_eq!(text.anchor, Anchor::Middle);
    assert_eq!(text.baseline, Baseline::Middle);
    assert_eq!(text.spans.len(), 1);
    assert_eq!(text.spans[0].style, Some(FontStyle::Italic));
    assert_eq!(text.spans[0].weight, Some(const { FontWeight::try_new(700.0).ok().unwrap() }));
    assert_eq!((text.spans[0].range.start, text.spans[0].range.end), (8, 18));
    Ok(())
}

// --- [ROUNDTRIPS]

#[rstest]
#[case::mirrored_x_with_slant(Affine::translate((10.0, 20.0)) * Affine::rotate(0.4) * Affine::scale_non_uniform(-1.0, 1.0) * Affine::skew(0.3, 0.0) * Affine::FLIP_Y)]
#[case::mirrored_y_with_slant(Affine::translate((5.0, -3.0)) * Affine::rotate(-0.6) * Affine::scale_non_uniform(1.0, -1.0) * Affine::skew(0.25, 0.0) * Affine::FLIP_Y)]
fn mirrored_single_line_text_roundtrips_placement_and_slant(#[case] target_affine: Affine) -> Result<(), Failure> {
    let mut reloaded = dxf_text_roundtrip(rasm_drawing::text::Text {
        content: Arc::from("Mirror"),
        family: FontFamily::Single(FontFamilyName::Generic(GenericFamily::SansSerif)),
        size: as_const!(StrictlyPositiveFinite, 4.0),
        placement: Placement::try_new(target_affine)?,
        anchor: Anchor::Start,
        baseline: Baseline::Alphabetic,
        ..
    })?;
    assert_affine_close(*projected_text(&mut reloaded)?.placement, target_affine, 1.0e-6);
    Ok(())
}

#[rstest]
#[case::rotated_mirrored_mtext(FRAC_PI_4)]
#[case::horizontal_mirrored_mtext(0.0)]
#[case::oblique_angle_mirrored_mtext(-0.7)]
fn mirrored_mtext_preserves_orientation_across_dxf_roundtrip(#[case] angle: f64) -> Result<(), Failure> {
    let target_affine = Affine::translate((15.0, 25.0)) * Affine::rotate(angle) * Affine::scale_non_uniform(-1.0, 1.0) * Affine::FLIP_Y;
    let mut reloaded = dxf_text_roundtrip(rasm_drawing::text::Text {
        content: Arc::from("Line 1\nLine 2"),
        family: FontFamily::Single(FontFamilyName::Generic(GenericFamily::SansSerif)),
        size: as_const!(StrictlyPositiveFinite, 5.0),
        placement: Placement::try_new(target_affine)?,
        anchor: Anchor::Start,
        baseline: Baseline::Top,
        spans: vec![Span { range: (0..6).into(), weight: Some(const { FontWeight::try_new(700.0).ok().unwrap() }), style: None, .. }],
        ..
    })?;
    let expected = target_affine * Affine::translate((0.0, 5.0));
    assert_affine_close(*projected_text(&mut reloaded)?.placement, expected, 1.0e-6);
    assert_matches!(
        reloaded.entities_mut().find_map(|entity| match entity {
            EntityType::MText(mtext) => mtext.dwg_x_direction.take(),
            _ => None,
        }),
        Some(_),
        "the roundtripped MTEXT at angle {angle} must have a direction to remove"
    );
    assert_affine_close(*projected_text(&mut reloaded)?.placement, expected, 1.0e-6);
    Ok(())
}
