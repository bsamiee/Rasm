use core::assert_matches;
use core::f64::consts::PI;
use std::sync::Arc;

use approx::{assert_abs_diff_eq, assert_relative_eq};
use color::{OpaqueColor, Srgb};
use kurbo::{Affine, BezPath, Line, ParamCurve as _, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::{NEVec, nev};
use parlance::{FontFamily, GenericFamily};
use proptest::strategy::{Just, Strategy};
use proptest::{prop_oneof, property_test};
use rasm_drawing::{
    Alignment, Color, Content, Dash, Dashes, DashesError, Deflection, DeflectionError, Descriptor, Element, Family, FamilyError, FontWeight, FontWeightError, Linetype, LineworkError, MiterLimit,
    MiterLimitError, Path, Pattern, Pen, Placement, PositiveLength, PositiveLengthError, Region, Resolution, ResolutionError, Side, Slant, SlantError, Target, Text, rebase, transform,
};
use rstest::rstest;
use typed_floats::tf64::{NonNaNFinite, PositiveFinite};
use typed_floats::{InvalidNumber, as_const};
use uom::si::angle::{degree, radian};
use uom::si::f64::{Angle, Length, LinearNumberDensity};
use uom::si::length::millimeter;
use uom::si::linear_number_density::per_millimeter;

use crate::{Failure, Missing, TOLERANCE, sample_glyph_run};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sample_pen() -> Pen { Pen { width: as_const!(PositiveFinite, 0.25), color: Color::Srgb(OpaqueColor::<Srgb>::new([0.1, 0.2, 0.3])), .. } }

fn sample_pattern(target: Target) -> Result<Pattern, Failure> {
    Ok(Pattern { families: nev![Family::try_new(Descriptor { angle: Angle::new::<radian>(0.0), origin: Point::ORIGIN, delta: Vec2::new(0.0, 2.0), dashes: None })?], target })
}

fn sample_linetype(target: Target) -> Result<Linetype, Failure> {
    Ok(Linetype { dashes: Dashes::try_new(nev![4.0, 2.0])?, alignment: Alignment::Start { dash_offset: NonNaNFinite::new(0.5)? }, target })
}

#[rstest]
#[case::single_odd(nev![3.0], vec![3.0, 3.0])]
#[case::triple_odd(nev![1.0, 2.0, 3.0], vec![1.0, 2.0, 3.0, 1.0, 2.0, 3.0])]
#[case::even_unchanged(nev![4.0, 1.5], vec![4.0, 1.5])]
fn dashes_accept_valid_patterns_and_double_odd_lengths(#[case] raw: NEVec<f64>, #[case] want: Vec<f64>) -> Result<(), Failure> {
    let dashes = Dashes::try_new(raw)?;
    assert_eq!(dashes.as_ref().as_slice(), want.as_slice());
    Ok(())
}

#[rstest]
#[case::all_zeros(nev![0.0, 0.0])]
#[case::negative_entry(nev![2.0, -1.0])]
#[case::nan_entry(nev![f64::NAN, 1.0])]
#[case::infinite_entry(nev![f64::INFINITY, 1.0])]
#[case::overflowing_period(nev![f64::MAX, f64::MAX])]
fn dashes_refuse_invalid_or_overflowing_patterns(#[case] raw: NEVec<f64>) {
    assert_eq!(Dashes::try_new(raw), Err(DashesError::PredicateViolated));
}

#[rstest]
#[case::zero_scale(Affine::scale(0.0))]
#[case::subnormal_determinant(Affine::scale(1.0e-160))]
#[case::non_finite_entry(Affine::translate((f64::NAN, 0.0)))]
#[case::infinite_entry(Affine::translate((f64::INFINITY, 0.0)))]
#[case::overflowing_inverse_translation(Affine::translate((1e200, 0.0)) * Affine::scale(1e-150))]
fn placement_refuses_singular_non_finite_or_non_invertible_affines(#[case] affine: Affine) {
    assert_matches!(Placement::try_new(affine), Err(LineworkError::Placement(refused)) if refused.as_coeffs().map(f64::to_bits) == affine.as_coeffs().map(f64::to_bits));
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
    let _width = PositiveFinite::new(0.0)?;
    assert_eq!(PositiveFinite::new(-f64::MIN_POSITIVE), Err(InvalidNumber::Negative));
    let _miter = MiterLimit::try_new(1.0)?;
    assert_eq!(MiterLimit::try_new(0.999_999), Err(MiterLimitError::GreaterOrEqualViolated));
    let _weight_min = FontWeight::try_new(1.0)?;
    let _weight_max = FontWeight::try_new(1000.0)?;
    assert_eq!(FontWeight::try_new(0.5), Err(FontWeightError::GreaterOrEqualViolated));
    assert_eq!(FontWeight::try_new(1000.5), Err(FontWeightError::LessOrEqualViolated));
    let _slant_min = Slant::try_new(Angle::new::<degree>(-90.0))?;
    let _slant_max = Slant::try_new(Angle::new::<degree>(90.0))?;
    assert_eq!(Slant::try_new(Angle::new::<degree>(90.1)), Err(SlantError::PredicateViolated));
    let _defl_min = Deflection::try_new(Angle::new::<radian>(0.0))?;
    let _defl_max = Deflection::try_new(Angle::new::<radian>(PI))?;
    assert_eq!(Deflection::try_new(Angle::new::<radian>(-0.01)), Err(DeflectionError::PredicateViolated));
    assert_eq!(Deflection::try_new(Angle::new::<radian>(PI + 0.01)), Err(DeflectionError::PredicateViolated));
    assert_eq!(Family::try_new(Descriptor { angle: Angle::new::<radian>(0.0), origin: Point::ORIGIN, delta: Vec2::new(1.0, 0.0), dashes: None }), Err(FamilyError::PredicateViolated));
    let _family = Family::try_new(Descriptor { angle: Angle::new::<radian>(0.0), origin: Point::ORIGIN, delta: Vec2::new(1.0, 1.0), dashes: None })?;
    Ok(())
}

#[test]
#[stacksafe::stacksafe]
fn transform_accumulates_overflowing_dash_and_offset_errors() -> Result<(), Failure> {
    let huge = Placement::try_new(Affine::scale(1.0e100))?;
    let path = Path::try_new(Line::new((0.0, 0.0), (1.0, 0.0)).to_path(0.01))?;
    let linetype = Linetype { dashes: Dashes::try_new(nev![1.0e220, 1.0e220])?, alignment: Alignment::Start { dash_offset: NonNaNFinite::new(1.0e220)? }, target: Target::Model };
    let element = Element::Stroke { path, pen: sample_pen(), linetype: Some(linetype) };
    let errors = transform(vec![element], huge).err().ok_or(Failure::Missing(Missing::OverflowError))?;
    assert_eq!(errors.len().get(), 1);
    let inner = match errors.first() {
        LineworkError::Element { index: 0, errors } => Ok(errors),
        LineworkError::Sweep(_) | LineworkError::Placement(_) | LineworkError::Scaled(_) | LineworkError::Spacing { .. } | LineworkError::Element { .. } | LineworkError::Layer { .. } =>
            Err(Failure::Missing(Missing::ElementError)),
    }?;
    assert_eq!(inner.len().get(), 2);
    assert_matches!(&*inner[0], LineworkError::Scaled(Dash::Array));
    assert_matches!(&*inner[1], LineworkError::Scaled(Dash::Offset));
    Ok(())
}

fn viewport_strategy() -> impl Strategy<Value = (Affine, f64)> {
    (-20.0_f64..20.0, -20.0_f64..20.0, -PI..PI, 0.1_f64..10.0).prop_map(|(tx, ty, angle, scale)| (Affine::translate((tx, ty)) * Affine::rotate(angle) * Affine::scale(scale), scale))
}

#[stacksafe::stacksafe]
fn check_transform_rebase(matrix: Affine, scale: f64, target: Target) -> Result<(), Failure> {
    let viewport = Placement::try_new(matrix)?;
    let pen = sample_pen();
    let region = Region::new(Rect::new(0.0, 0.0, 4.0, 3.0), FillRule::NonZero, TOLERANCE)?;
    let path = Path::try_new(Line::new((0.0, 0.0), (5.0, 2.0)).to_path(1.0e-4))?;
    let base_place = Placement::try_new(Affine::translate((1.0, 2.0)))?;
    let text = Text { content: Arc::from("A1"), family: FontFamily::Single(GenericFamily::SansSerif.into()), size: as_const!(StrictlyPositiveFinite, 3.5), placement: base_place, target, .. };
    let stroke = Element::Stroke { path, pen: pen.clone(), linetype: Some(sample_linetype(target)?) };
    let elements = vec![
        stroke.clone(),
        Element::Fill { region: region.clone(), color: pen.color.clone(), .. },
        Element::Hatch { region: region.clone(), pattern: sample_pattern(target)?, placement: base_place, pen: pen.clone() },
        Element::Text { text, color: pen.color.clone(), .. },
        Element::Glyphs { run: sample_glyph_run(target, base_place), color: pen.color.clone(), .. },
        Element::Placed { content: Content::Svg(Arc::from(b"<svg/>".as_slice())), placement: base_place, .. },
        Element::Clip { region, keep: Side::Inside, elements: vec![stroke].into() },
    ];
    let direct = transform(elements.clone(), viewport)?;
    let via_rebase = transform(rebase(elements, viewport)?, viewport)?;
    let mark_scale = match target {
        Target::Model => scale,
        Target::Drafting => 1.0,
    };
    let check = |drawn: &[Element], expected_target: Target| -> Result<(), Failure> {
        match drawn {
            [
                Element::Stroke { path: moved_path, pen: stroke_pen, linetype: Some(linetype) },
                Element::Fill { region: fill, .. },
                Element::Hatch { region: hatch, pattern, placement: hatch_place, .. },
                Element::Text { text: moved_text, .. },
                Element::Glyphs { run, .. },
                Element::Placed { placement: placed, .. },
                Element::Clip { region: clip, keep: Side::Inside, elements: inner },
            ] => {
                let [segment] = <[_; 1]>::try_from(moved_path.segments().collect::<Vec<_>>()).map_err(|_| Failure::Missing(Missing::OneTransformedSegment))?;
                assert_abs_diff_eq!(segment.start().distance(matrix * Point::ORIGIN), 0.0, epsilon = 1.0e-9);
                assert_abs_diff_eq!(segment.end().distance(matrix * Point::new(5.0, 2.0)), 0.0, epsilon = 1.0e-9);
                assert_eq!(stroke_pen, &pen);
                assert_eq!([linetype.target, pattern.target, moved_text.target, run.target], [expected_target; 4]);
                let [on, off] = linetype.dashes.as_ref().as_array::<2>().ok_or(Failure::Missing(Missing::TwoDashLengths))?;
                let dash_offset = match linetype.alignment {
                    Alignment::Start { dash_offset } => Ok(dash_offset),
                    Alignment::Center | Alignment::Corners { .. } => Err(Failure::Missing(Missing::StartAlignment)),
                }?;
                assert_relative_eq!(*on, 4.0 * mark_scale, epsilon = 1.0e-9);
                assert_relative_eq!(*off, 2.0 * mark_scale, epsilon = 1.0e-9);
                assert_relative_eq!(dash_offset.get(), 0.5 * mark_scale, epsilon = 1.0e-9);
                let areas = [fill, hatch, clip];
                assert_relative_eq!(areas.map(|area| area.area().abs()), [12.0 * scale * scale; 3], epsilon = 1.0e-8);
                assert_eq!(areas.map(|area| area.winding(matrix * Point::new(2.0, 1.5)).abs()), [1; 3]);
                let placements = [*hatch_place, moved_text.placement, run.placement, *placed];
                assert_abs_diff_eq!(placements.map(|placement| (*placement * Point::ORIGIN).distance(matrix * Point::new(1.0, 2.0))), [0.0; 4], epsilon = 1.0e-9);
                assert_relative_eq!(
                    placements.map(|placement| (*placement * Point::new(1.0, 0.0)).distance(*placement * Point::ORIGIN)),
                    [mark_scale, mark_scale, mark_scale, scale],
                    epsilon = 1.0e-9
                );
                assert_eq!(inner.as_slice(), &drawn[..1]);
                Ok(())
            }
            _ => Err(Failure::Missing(Missing::TransformedElementsInPaintOrder)),
        }
    };
    check(&direct, target)?;
    check(&via_rebase, Target::Model)
}

#[property_test]
fn transform_of_rebased_elements_matches_intended_model_and_paper_scales(
    #[strategy = viewport_strategy()] viewport: (Affine, f64),
    #[strategy = prop_oneof![Just(Target::Drafting), Just(Target::Model)]] target: Target,
) {
    let (matrix, scale) = viewport;
    check_transform_rebase(matrix, scale, target)?;
}
