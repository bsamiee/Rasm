use core::assert_matches;
use core::f64::consts::{FRAC_PI_2, PI};
use std::sync::Arc;

use approx::assert_relative_eq;
use color::{OpaqueColor, Srgb};
use kurbo::{Affine, BezPath, Line, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::{NEVec, nev};
use parlance::{FontFamily, GenericFamily};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::{
    Alignment, Color, Content, Dash, Dashes, DashesError, Deflection, DeflectionError, Descriptor, Element, Family, FamilyError, FontWeight, FontWeightError, Linetype, LineworkError, MiterLimit,
    MiterLimitError, Path, Pattern, Pen, Placement, PositiveLength, PositiveLengthError, Region, Resolution, ResolutionError, Side, Slant, SlantError, Target, Text, Width, WidthError, rebase,
    transform,
};
use rstest::rstest;
use typed_floats::tf64::{NonNaNFinite, StrictlyPositiveFinite};
use uom::si::f64::{Length, LinearNumberDensity};
use uom::si::length::millimeter;
use uom::si::linear_number_density::per_millimeter;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sample_pen() -> Result<Pen, Failure> { Ok(Pen { width: Width::try_new(0.25)?, color: Color::Srgb(OpaqueColor::<Srgb>::new([0.1, 0.2, 0.3])), .. }) }

fn sample_pattern(target: Target) -> Result<Pattern, Failure> {
    Ok(Pattern { families: nev![Family::try_new(Descriptor { angle: 0.0, origin: Point::ORIGIN, delta: Vec2::new(0.0, 2.0), dashes: None })?], target })
}

fn sample_linetype(target: Target) -> Result<Linetype, Failure> {
    Ok(Linetype { dashes: Dashes::try_new(nev![4.0, 2.0])?, alignment: Alignment::Start { dash_offset: NonNaNFinite::new(0.5)? }, target })
}

#[rstest]
#[case::single_odd(nev![3.0], vec![3.0, 3.0])]
#[case::triple_odd(nev![1.0, 2.0, 3.0], vec![1.0, 2.0, 3.0, 1.0, 2.0, 3.0])]
#[case::even_unchanged(nev![4.0, 1.5], vec![4.0, 1.5])]
#[case::zero_dot_allowed(nev![0.0, 2.5], vec![0.0, 2.5])]
fn dashes_accept_valid_patterns_and_double_odd_lengths(#[case] raw: NEVec<f64>, #[case] want: Vec<f64>) -> Result<(), Failure> {
    let dashes = Dashes::try_new(raw)?;
    assert_eq!(dashes.as_ref().as_slice(), want.as_slice());
    Ok(())
}

#[rstest]
#[case::all_zeros(nev![0.0, 0.0])]
#[case::single_zero(nev![0.0])]
#[case::negative_entry(nev![2.0, -1.0])]
#[case::nan_entry(nev![f64::NAN, 1.0])]
#[case::infinite_entry(nev![f64::INFINITY, 1.0])]
#[case::overflowing_period(nev![f64::MAX, f64::MAX])]
fn dashes_refuse_invalid_or_overflowing_patterns(#[case] raw: NEVec<f64>) {
    assert_eq!(Dashes::try_new(raw), Err(DashesError::PredicateViolated));
}

#[rstest]
#[case::identity(Affine::IDENTITY)]
#[case::scale_and_rotate(Affine::scale(2.5) * Affine::rotate(FRAC_PI_2))]
#[case::reflection(Affine::FLIP_Y * Affine::translate((3.0, -4.0)))]
fn placement_accepts_invertible_affines_with_finite_inverses(#[case] affine: Affine) -> Result<(), Failure> {
    let placement = Placement::try_new(affine)?;
    assert!(placement.inverse().is_finite(), "placement inverse must be finite for {affine:?}");
    Ok(())
}

#[rstest]
#[case::zero_scale(Affine::scale(0.0))]
#[case::subnormal_determinant(Affine::scale(1e-160))]
#[case::non_finite_entry(Affine::translate((f64::NAN, 0.0)))]
#[case::infinite_entry(Affine::translate((f64::INFINITY, 0.0)))]
#[case::overflowing_inverse_translation(Affine::translate((1e200, 0.0)) * Affine::scale(1e-150))]
fn placement_refuses_singular_non_finite_or_non_invertible_affines(#[case] affine: Affine) {
    assert_matches!(Placement::try_new(affine), Err(LineworkError::Placement(_)));
}

#[rstest]
#[case::nan(BezPath::from_vec(vec![kurbo::PathEl::MoveTo(Point::new(f64::NAN, 0.0))]), linesweeper::Error::NaN)]
#[case::infinity(BezPath::from_vec(vec![kurbo::PathEl::MoveTo(Point::new(f64::INFINITY, 0.0))]), linesweeper::Error::Infinity)]
fn path_refuses_non_finite_coordinates_by_kind(#[case] raw: BezPath, #[case] want: linesweeper::Error) {
    assert_eq!(Path::try_new(raw), Err(want));
}

#[test]
fn scalar_newtypes_enforce_their_exact_bounds() -> Result<(), Failure> {
    let _len = PositiveLength::try_new(Length::new::<millimeter>(1.0))?;
    assert_eq!(PositiveLength::try_new(Length::new::<millimeter>(0.0)), Err(PositiveLengthError::PredicateViolated));
    assert_eq!(PositiveLength::try_new(Length::new::<millimeter>(-1.0)), Err(PositiveLengthError::PredicateViolated));
    let _res = Resolution::try_new(LinearNumberDensity::new::<per_millimeter>(10.0))?;
    assert_eq!(Resolution::try_new(LinearNumberDensity::new::<per_millimeter>(0.0)), Err(ResolutionError::PredicateViolated));
    let _width = Width::try_new(0.0)?;
    assert_eq!(Width::try_new(-f64::MIN_POSITIVE), Err(WidthError::GreaterOrEqualViolated));
    let _miter = MiterLimit::try_new(1.0)?;
    assert_eq!(MiterLimit::try_new(0.999_999), Err(MiterLimitError::GreaterOrEqualViolated));
    let _weight_min = FontWeight::try_new(1.0)?;
    let _weight_max = FontWeight::try_new(1000.0)?;
    assert_eq!(FontWeight::try_new(0.5), Err(FontWeightError::GreaterOrEqualViolated));
    assert_eq!(FontWeight::try_new(1000.5), Err(FontWeightError::LessOrEqualViolated));
    let _slant_min = Slant::try_new(-90.0)?;
    let _slant_max = Slant::try_new(90.0)?;
    assert_eq!(Slant::try_new(90.1), Err(SlantError::LessOrEqualViolated));
    let _defl_min = Deflection::try_new(0.0)?;
    let _defl_max = Deflection::try_new(PI)?;
    assert_eq!(Deflection::try_new(-0.01), Err(DeflectionError::GreaterOrEqualViolated));
    assert_eq!(Deflection::try_new(PI + 0.01), Err(DeflectionError::LessOrEqualViolated));
    assert_eq!(Family::try_new(Descriptor { angle: 0.0, origin: Point::ORIGIN, delta: Vec2::new(1.0, 0.0), dashes: None }), Err(FamilyError::PredicateViolated));
    let _family = Family::try_new(Descriptor { angle: 0.0, origin: Point::ORIGIN, delta: Vec2::new(1.0, 1.0), dashes: None })?;
    Ok(())
}

#[test]
#[stacksafe::stacksafe]
fn transform_accumulates_overflowing_dash_and_offset_errors() -> Result<(), Failure> {
    let huge = Placement::try_new(Affine::scale(1e100))?;
    let path = Path::try_new(Line::new((0.0, 0.0), (1.0, 0.0)).to_path(0.01))?;
    let linetype = Linetype { dashes: Dashes::try_new(nev![1e220, 1e220])?, alignment: Alignment::Start { dash_offset: NonNaNFinite::new(1e220)? }, target: Target::Model };
    let element = Element::Stroke { path, pen: sample_pen()?, linetype: Some(linetype) };
    let Err(errors) = transform(vec![element], huge) else {
        return Err(Failure::Missing("overflow error"));
    };
    assert_eq!(errors.len().get(), 1);
    let LineworkError::Element { index: 0, errors: inner } = errors.first() else {
        return Err(Failure::Missing("Element error"));
    };
    assert_eq!(inner.len().get(), 2);
    assert_matches!(&*inner[0], LineworkError::Scaled(Dash::Array));
    assert_matches!(&*inner[1], LineworkError::Scaled(Dash::Offset));
    Ok(())
}

fn viewport_strategy() -> impl Strategy<Value = Affine> {
    (-20.0_f64..20.0, -20.0_f64..20.0, -PI..PI, 0.1_f64..10.0)
        .prop_map(|(tx, ty, angle, scale)| Affine::translate((tx, ty)) * Affine::rotate(angle) * Affine::scale(scale))
}

fn check_transform_rebase(matrix: Affine) -> Result<(), Failure> {
    let viewport = Placement::try_new(matrix)?;
    let tolerance = StrictlyPositiveFinite::new(1e-4)?;
    let pen = sample_pen()?;
    let region = Region::new(Rect::new(0.0, 0.0, 4.0, 3.0), FillRule::NonZero, tolerance)?;
    let path = Path::try_new(Line::new((0.0, 0.0), (5.0, 2.0)).to_path(1e-4))?;
    let base_place = Placement::try_new(Affine::translate((1.0, 2.0)))?;
    let text = Text {
        content: Arc::from("A1"),
        family: FontFamily::Single(GenericFamily::SansSerif.into()),
        size: StrictlyPositiveFinite::new(3.5)?,
        placement: base_place,
        target: Target::Drafting,
        ..
    };
    let elements = vec![
        Element::Stroke { path: path.clone(), pen: pen.clone(), linetype: Some(sample_linetype(Target::Drafting)?) },
        Element::Stroke { path, pen: pen.clone(), linetype: Some(sample_linetype(Target::Model)?) },
        Element::Fill { region: region.clone(), color: pen.color.clone(), .. },
        Element::Hatch { region: region.clone(), pattern: sample_pattern(Target::Drafting)?, placement: base_place, pen: pen.clone() },
        Element::Text { text, color: pen.color.clone(), .. },
        Element::Placed { content: Content::Svg(Arc::from(b"<svg/>".as_slice())), placement: base_place, .. },
        Element::Clip { region, keep: Side::Inside, elements: vec![Element::Hatch { region: Region::default(), pattern: sample_pattern(Target::Model)?, placement: base_place, pen }].into() },
    ];
    let direct = transform(elements.clone(), viewport)?;
    let via_rebase = transform(rebase(elements, viewport)?, viewport)?;
    assert_eq!(direct.len(), via_rebase.len());
    for (left, right) in direct.iter().zip(&via_rebase) {
        match (left, right) {
            (Element::Stroke { linetype: Some(lhs), .. }, Element::Stroke { linetype: Some(rhs), .. }) => {
                assert_eq!(rhs.target, Target::Model);
                for (dash_a, dash_b) in lhs.dashes.iter().zip(rhs.dashes.iter()) {
                    assert_relative_eq!(dash_a, dash_b, epsilon = 1e-10, max_relative = 1e-10);
                }
            }
            (Element::Hatch { placement: place_a, .. }, Element::Hatch { placement: place_b, pattern: pat_b, .. }) => {
                assert_eq!(pat_b.target, Target::Model);
                for (coeff_a, coeff_b) in place_a.as_coeffs().iter().zip(place_b.as_coeffs().iter()) {
                    assert_relative_eq!(coeff_a, coeff_b, epsilon = 1e-10, max_relative = 1e-10);
                }
            }
            (Element::Text { text: text_a, .. }, Element::Text { text: text_b, .. }) => {
                assert_eq!(text_b.target, Target::Model);
                for (coeff_a, coeff_b) in text_a.placement.as_coeffs().iter().zip(text_b.placement.as_coeffs().iter()) {
                    assert_relative_eq!(coeff_a, coeff_b, epsilon = 1e-10, max_relative = 1e-10);
                }
            }
            _ => {}
        }
    }
    Ok(())
}

#[property_test]
fn transform_of_rebased_elements_matches_direct_transform(#[strategy = viewport_strategy()] matrix: Affine) {
    if let Err(err) = check_transform_rebase(matrix) {
        prop_assert!(false, "{err}");
    }
}
