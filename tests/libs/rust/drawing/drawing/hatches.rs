use core::assert_matches;
use core::f64::consts::FRAC_PI_4;

use approx::assert_abs_diff_eq;
use kurbo::{Affine, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::nev;
use rasm_drawing::{Dashes, Descriptor, Family, LineworkError, Pattern, Placement, Region, Target, hatches};
use rstest::rstest;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tol(value: f64) -> Result<StrictlyPositiveFinite, Failure> { Ok(StrictlyPositiveFinite::new(value)?) }

#[rstest]
#[case::horizontal_2mm(0.0, Point::ORIGIN, Vec2::new(0.0, 2.0), 60.0)]
#[case::horizontal_offset_1mm(0.0, Point::new(0.0, 1.0), Vec2::new(0.0, 2.0), 50.0)]
#[case::vertical_2mm(core::f64::consts::FRAC_PI_2, Point::ORIGIN, Vec2::new(0.0, 2.0), 60.0)]
#[case::diagonal_45(FRAC_PI_4, Point::ORIGIN, Vec2::new(0.0, core::f64::consts::SQRT_2), 70.710_678_118_654_76)]
fn hatch_expand_total_length_matches_analytical_chords(#[case] angle: f64, #[case] origin: Point, #[case] delta: Vec2, #[case] want_length: f64) -> Result<(), Failure> {
    let tolerance = tol(1e-4)?;
    let square = Region::new(Rect::new(0.0, 0.0, 10.0, 10.0), FillRule::NonZero, tolerance)?;
    let pattern = Pattern { families: nev![Family::try_new(Descriptor { angle, origin, delta, dashes: None })?], target: Target::Model };
    let expanded = hatches::expand(&square, &pattern, Placement::default(), tolerance)?;
    let total_length = expanded.segments().map(|seg| seg.perimeter(1e-4)).sum::<f64>();
    assert_abs_diff_eq!(total_length, want_length, epsilon = 1e-2);
    Ok(())
}

#[test]
fn hatch_expand_handles_staggered_dashes_and_anisotropic_scale() -> Result<(), Failure> {
    let tolerance = tol(1e-4)?;
    let rect = Region::new(Rect::new(0.0, 0.0, 12.0, 8.0), FillRule::NonZero, tolerance)?;
    let family = Family::try_new(Descriptor { angle: 0.0, origin: Point::new(0.0, 1.0), delta: Vec2::new(1.5, 2.0), dashes: Some(Dashes::try_new(nev![2.0, 2.0])?) })?;
    let pattern = Pattern { families: nev![family], target: Target::Model };
    let expanded = hatches::expand(&rect, &pattern, Placement::try_new(Affine::scale_non_uniform(1.0, 2.0))?, tolerance)?;
    let total_length = expanded.segments().map(|seg| seg.perimeter(1e-4)).sum::<f64>();
    assert!(total_length > 10.0, "staggered dashed hatch must produce visible dashes");
    Ok(())
}

#[test]
fn hatch_expand_accumulates_spacing_errors_below_tolerance() -> Result<(), Failure> {
    let tolerance = tol(0.5)?;
    let square = Region::new(Rect::new(0.0, 0.0, 10.0, 10.0), FillRule::NonZero, tolerance)?;
    let tight_a = Family::try_new(Descriptor { angle: 0.0, origin: Point::ORIGIN, delta: Vec2::new(0.0, 0.1), dashes: None })?;
    let ok_mid = Family::try_new(Descriptor { angle: 0.0, origin: Point::ORIGIN, delta: Vec2::new(0.0, 2.0), dashes: None })?;
    let tight_b = Family::try_new(Descriptor { angle: FRAC_PI_4, origin: Point::ORIGIN, delta: Vec2::new(0.0, 0.2), dashes: None })?;
    let pattern = Pattern { families: nev![tight_a, ok_mid, tight_b], target: Target::Model };
    let Err(errors) = hatches::expand(&square, &pattern, Placement::default(), tolerance) else {
        return Err(Failure::Missing("Spacing errors"));
    };
    assert_eq!(errors.len().get(), 2);
    assert_matches!(errors[0], LineworkError::Spacing { family: 0, .. });
    assert_matches!(errors[1], LineworkError::Spacing { family: 2, .. });
    Ok(())
}

#[test]
fn hatch_expand_snapshot_of_crosshatch_square() -> Result<(), Failure> {
    let tolerance = tol(1e-3)?;
    let square = Region::new(Rect::new(0.0, 0.0, 10.0, 10.0), FillRule::NonZero, tolerance)?;
    let fam_a = Family::try_new(Descriptor { angle: 0.0, origin: Point::new(0.0, 2.5), delta: Vec2::new(0.0, 2.5), dashes: None })?;
    let fam_b = Family::try_new(Descriptor { angle: 0.0, origin: Point::new(0.0, 1.25), delta: Vec2::new(1.0, 2.5), dashes: Some(Dashes::try_new(nev![2.0, 2.0])?) })?;
    let pattern = Pattern { families: nev![fam_a, fam_b], target: Target::Model };
    let expanded = hatches::expand(&square, &pattern, Placement::default(), tolerance)?;
    insta::with_settings!({ prepend_module_to_snapshot => false }, {
        insta::assert_snapshot!("hatch-expand-square", expanded.to_svg());
    });
    Ok(())
}
