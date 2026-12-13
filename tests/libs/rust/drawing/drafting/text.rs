use core::assert_matches;
use core::f64::consts::{FRAC_PI_2, FRAC_PI_4, PI};
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use kurbo::{Point, Shape as _, Vec2};
use linebender_resource_handle::Blob;
use parlance::{FontFamily, FontFamilyName, GenericFamily};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drafting::{Annotation, DraftingError, Frame, Geometry, Label, Lookup, Note, Output, Typesetter, draw};
use rasm_drawing::{Element, Placement, Text};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use uom::si::angle::radian;
use uom::si::f64::Angle;

use crate::{Failure, Missing, default_style, glyph_run, test_typesetter};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn typesetter_reports_corrupt_fonts_and_unknown_generic_or_fallback_families() -> Result<(), Failure> {
    let bad_blob = Blob::new(Arc::new(b"not a valid font".to_vec()));
    let errors = Typesetter::new([bad_blob], [(GenericFamily::Serif, Arc::from("MissingFont"))], [(parlance::Script::from_bytes(*b"Latn"), Arc::from("MissingFallback"))])
        .err()
        .ok_or(Failure::Missing(Missing::Refusal))?;
    assert_eq!(errors.len().get(), 3);
    assert_matches!(errors[0], DraftingError::Font { position: 0 });
    assert_matches!(&errors[1], DraftingError::Unknown { lookup: Lookup::Family, name } if name.as_ref() == "MissingFont");
    assert_matches!(&errors[2], DraftingError::Unknown { lookup: Lookup::Family, name } if name.as_ref() == "MissingFallback");
    Ok(())
}

#[test]
fn typeset_and_shape_produce_glyphs_and_non_empty_outlines() -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let text = Text { content: Arc::from("H"), family: FontFamily::Single(GenericFamily::SansSerif.into()), size: as_const!(StrictlyPositiveFinite, 5.0), placement: Placement::default(), .. };
    let block = typesetter.typeset(&text)?;
    let [run] = <&[_; 1]>::try_from(block.runs.as_slice()).map_err(|_| Failure::Missing(Missing::GlyphRun))?;
    assert_eq!(run.text.as_ref(), "H");
    assert_eq!(run.glyphs.len(), 1);

    let element = Element::Text { text, color: style.pen.color, .. };
    let as_glyphs = typesetter.shape(vec![element.clone()], Output::Glyphs)?;
    assert_matches!(&as_glyphs, [Element::Glyphs { run: shaped, .. }] if shaped.text.as_ref() == "H" && shaped.glyphs.len() == 1);

    let as_outlines = typesetter.shape(vec![element], Output::Outlines(style.tolerance))?;
    let region = match as_outlines.as_slice() {
        [Element::Fill { region, .. }] => Ok(region),
        _ => Err(Failure::Missing(Missing::GlyphOutline)),
    }?;
    assert_eq!(run.family.as_ref(), "Libertinus Serif");
    let face = ttf_parser::Face::parse(run.font.data.data(), run.font.index)?;
    let glyph = face.glyph_index('H').ok_or(Failure::Missing(Missing::FontMetric))?;
    assert_eq!(run.glyphs[0].id, u32::from(glyph.0));
    let glyph_box = face.glyph_bounding_box(glyph).ok_or(Failure::Missing(Missing::FontMetric))?;
    let cap_height = face.capital_height().ok_or(Failure::Missing(Missing::FontMetric))?;
    let ink_height = f64::from(glyph_box.y_max - glyph_box.y_min);
    assert_abs_diff_eq!(region.bounding_box().height(), 5.0 * ink_height / f64::from(cap_height), epsilon = 1.0e-3);
    assert!(region.area().abs() > 1.0, "H ink area at 5 mm ISO cap height");

    let unknown_text =
        Text { content: Arc::from("X"), family: FontFamily::Single(FontFamilyName::Named("NoSuchFamily".into())), size: as_const!(StrictlyPositiveFinite, 5.0), placement: Placement::default(), .. };
    let unknown_errs = typesetter.typeset(&unknown_text).err().ok_or(Failure::Missing(Missing::Refusal))?;
    assert_matches!(unknown_errs.first(), DraftingError::Unknown { lookup: Lookup::Family, .. });

    let no_cap_text = Text { content: Arc::from("X"), family: FontFamily::Single(GenericFamily::Monospace.into()), size: as_const!(StrictlyPositiveFinite, 5.0), placement: Placement::default(), .. };
    let cap_errs = typesetter.typeset(&no_cap_text).err().ok_or(Failure::Missing(Missing::Refusal))?;
    assert_matches!(cap_errs.first(), DraftingError::Face { defect: rasm_drafting::Defect::CapHeight, .. });
    Ok(())
}

#[rstest]
#[case::east(0.0, 0.0)]
#[case::north_east(FRAC_PI_4, FRAC_PI_4)]
#[case::vertical_up(FRAC_PI_2, -FRAC_PI_2)]
#[case::north_west(3.0 * FRAC_PI_4, -FRAC_PI_4)]
#[case::west(PI, 0.0)]
#[case::south_west(-3.0 * FRAC_PI_4, FRAC_PI_4)]
#[case::vertical_down(-FRAC_PI_2, -FRAC_PI_2)]
#[case::south_east(-FRAC_PI_4, -FRAC_PI_4)]
fn note_orientation_keeps_iso_right_reading_across_all_octants(#[case] angle_rad: f64, #[case] wanted_rad: f64) -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let note = Note { at: Point::new(10.0, 20.0), angle: Angle::new::<radian>(angle_rad), label: Label { content: Arc::from("A1"), .. }, .. };
    let drawing = draw(&mut typesetter, &style, Placement::default(), [Annotation::Note(note)])?;
    let run = drawing.graphics[0].elements.iter().find_map(glyph_run).ok_or(Failure::Missing(Missing::GlyphRun))?;
    let [axis_x, axis_y, ..] = run.placement.as_coeffs();
    let direction = Vec2::new(axis_x, axis_y).normalize();
    let expected = Vec2::from_angle(wanted_rad);
    assert_abs_diff_eq!(direction.x, expected.x, epsilon = 1.0e-9);
    assert_abs_diff_eq!(direction.y, expected.y, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn label_with_zero_fit_width_refuses_with_geometry_extent_not_singular_placement() -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let note = Note { at: Point::ORIGIN, label: Label { content: Arc::from("FIT"), fit: Some(as_const!(PositiveFinite, 0.0)), .. }, .. };
    let errors = draw(&mut typesetter, &style, Placement::default(), [Annotation::Note(note)]).err().ok_or(Failure::Missing(Missing::Refusal))?;
    assert_matches!(errors.first(), DraftingError::Within { source: DraftingError::Geometry(Geometry::Extent), .. });
    Ok(())
}

#[property_test(config = ProptestConfig::with_cases(24))]
fn every_label_frame_encloses_its_padded_extent(
    #[strategy = proptest::sample::select(vec![Frame::Rectangle, Frame::Capsule, Frame::Circle, Frame::Hexagon, Frame::Triangle, Frame::Underline])] frame: Frame,
    #[strategy = 0.25_f64..3.0] gap: f64,
) -> Result<(), TestCaseError> {
    let err = |error: Failure| TestCaseError::fail(error.to_string());
    let mut typesetter = test_typesetter().map_err(err)?;
    let style = default_style().map_err(err)?;
    let style = rasm_drafting::Style { gap: PositiveFinite::new(gap).map_err(Failure::from).map_err(err)?, ..style };
    let content = Arc::<str>::from("TAG");
    let block = typesetter
        .typeset(&Text { content: Arc::clone(&content), family: style.lettering.family.clone(), size: style.lettering.size, placement: Placement::default(), .. })
        .map_err(Failure::from)
        .map_err(err)?;
    let note = Note { at: Point::ORIGIN, label: Label { content, frame: Some(frame), .. }, .. };
    let framed = draw(&mut typesetter, &style, Placement::default(), [Annotation::Note(note)]).map_err(Failure::from).map_err(err)?;
    let inner = block.extent.inflate(gap, gap);
    let outer = framed.mask.bounding_box();
    prop_assert!(
        outer.x0 <= inner.x0 + 1.0e-2 && outer.y0 <= inner.y0 + 1.0e-2 && outer.x1 >= inner.x1 - 1.0e-2 && outer.y1 >= inner.y1 - 1.0e-2,
        "{frame:?}, gap {gap}: frame {outer:?} fails to circumscribe padded text {inner:?}"
    );
    Ok(())
}
