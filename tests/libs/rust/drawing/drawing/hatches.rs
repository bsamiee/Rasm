use core::assert_matches;
use core::f64::consts::{FRAC_PI_2, FRAC_PI_4, SQRT_2};

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use kurbo::{Affine, ParamCurve as _, Point, Rect, Shape as _, Vec2};
use linesweeper::FillRule;
use nonempty_collections::nev;
use rasm_drawing::{Dashes, Descriptor, Family, LineworkError, Pattern, Placement, Region, Target, hatches};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::radian;
use uom::si::f64::Angle;
use uom::si::ratio::ratio;

use crate::{Failure, Missing, TOLERANCE};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::horizontal_2mm(Angle::new::<radian>(0.0), Point::ORIGIN, Vec2::new(0.0, 2.0), 60.0)]
#[case::horizontal_offset_1mm(Angle::new::<radian>(0.0), Point::new(0.0, 1.0), Vec2::new(0.0, 2.0), 50.0)]
#[case::vertical_2mm(Angle::new::<radian>(FRAC_PI_2), Point::ORIGIN, Vec2::new(0.0, 2.0), 60.0)]
#[case::diagonal_45(Angle::new::<radian>(FRAC_PI_4), Point::ORIGIN, Vec2::new(0.0, SQRT_2), 70.710_678_118_654_76)]
fn hatch_expand_total_length_matches_analytical_chords(#[case] angle: Angle, #[case] origin: Point, #[case] delta: Vec2, #[case] want_length: f64) -> Result<(), Failure> {
    let tolerance = TOLERANCE;
    let square = Region::new(Rect::new(0.0, 0.0, 10.0, 10.0), FillRule::NonZero, tolerance)?;
    let pattern = Pattern { families: nev![Family::try_new(Descriptor { angle, origin, delta, dashes: None })?], target: Target::Model };
    let expanded = hatches::expand(&square, &pattern, Placement::default(), tolerance)?;
    let total_length = expanded.segments().map(|seg| seg.perimeter(1.0e-4)).sum::<f64>();
    assert_abs_diff_eq!(total_length, want_length, epsilon = 1.0e-2);
    let direction = Vec2::new(angle.cos().get::<ratio>(), angle.sin().get::<ratio>());
    let transverse = expanded.segments().map(|seg| (seg.end() - seg.start()).cross(direction).abs()).sum::<f64>();
    assert_abs_diff_eq!(transverse, 0.0, epsilon = 1.0e-4);
    Ok(())
}

#[test]
fn hatch_expand_handles_staggered_dashes_and_anisotropic_scale() -> Result<(), Failure> {
    let tolerance = TOLERANCE;
    let rect = Region::new(Rect::new(0.0, 0.0, 12.0, 8.0), FillRule::NonZero, tolerance)?;
    let family = Family::try_new(Descriptor { angle: Angle::new::<radian>(0.0), origin: Point::new(0.0, 1.0), delta: Vec2::new(1.5, 2.0), dashes: Some(Dashes::try_new(nev![2.0, 2.0])?) })?;
    let pattern = Pattern { families: nev![family], target: Target::Model };
    let expanded = hatches::expand(&rect, &pattern, Placement::try_new(Affine::scale_non_uniform(1.0, 2.0))?, tolerance)?;
    let rows = expanded
        .segments()
        .map(|piece| {
            let (start, end) = (piece.start(), piece.end());
            (start.y, start.x.min(end.x), start.x.max(end.x), end.y)
        })
        .sorted_by(|left, right| left.0.total_cmp(&right.0).then(left.1.total_cmp(&right.1)))
        .collect::<Vec<_>>();
    assert_eq!(rows, [(2.0, 0.0, 2.0, 2.0), (2.0, 4.0, 6.0, 2.0), (2.0, 8.0, 10.0, 2.0), (6.0, 1.5, 3.5, 6.0), (6.0, 5.5, 7.5, 6.0), (6.0, 9.5, 11.5, 6.0)]);
    Ok(())
}

#[test]
fn hatch_expand_accumulates_spacing_errors_below_tolerance() -> Result<(), Failure> {
    let tolerance = as_const!(StrictlyPositiveFinite, 0.5);
    let square = Region::new(Rect::new(0.0, 0.0, 10.0, 10.0), FillRule::NonZero, tolerance)?;
    let tight_a = Family::try_new(Descriptor { angle: Angle::new::<radian>(0.0), origin: Point::ORIGIN, delta: Vec2::new(0.0, 0.1), dashes: None })?;
    let ok_mid = Family::try_new(Descriptor { angle: Angle::new::<radian>(0.0), origin: Point::ORIGIN, delta: Vec2::new(0.0, 2.0), dashes: None })?;
    let tight_b = Family::try_new(Descriptor { angle: Angle::new::<radian>(FRAC_PI_4), origin: Point::ORIGIN, delta: Vec2::new(0.0, 0.2), dashes: None })?;
    let pattern = Pattern { families: nev![tight_a, ok_mid, tight_b], target: Target::Model };
    let errors = hatches::expand(&square, &pattern, Placement::default(), tolerance).err().ok_or(Failure::Missing(Missing::SpacingErrors))?;
    assert_eq!(errors.len().get(), 2);
    assert_matches!(errors[0], LineworkError::Spacing { family: 0, .. });
    assert_matches!(errors[1], LineworkError::Spacing { family: 2, .. });
    Ok(())
}

#[test]
fn hatch_expand_combines_both_families_in_a_crosshatch() -> Result<(), Failure> {
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-3);
    let rect = Region::new(Rect::new(0.0, 0.0, 8.0, 7.0), FillRule::NonZero, tolerance)?;
    let horizontal = Family::try_new(Descriptor { angle: Angle::new::<radian>(0.0), origin: Point::new(0.0, 2.0), delta: Vec2::new(0.0, 4.0), dashes: None })?;
    let vertical = Family::try_new(Descriptor { angle: Angle::new::<radian>(FRAC_PI_2), origin: Point::new(1.0, 0.0), delta: Vec2::new(0.0, 3.0), dashes: None })?;
    let pattern = Pattern { families: nev![horizontal, vertical], target: Target::Model };
    let expanded = hatches::expand(&rect, &pattern, Placement::default(), tolerance)?;
    let segments = expanded
        .segments()
        .map(|piece| {
            let (start, end) = (piece.start(), piece.end());
            [start.x.min(end.x), start.y.min(end.y), start.x.max(end.x), start.y.max(end.y)]
        })
        .sorted_by(|left, right| left[0].total_cmp(&right[0]).then(left[1].total_cmp(&right[1])))
        .collect::<Vec<_>>();
    assert_abs_diff_eq!(segments.as_slice(), &[[0.0, 2.0, 8.0, 2.0], [0.0, 6.0, 8.0, 6.0], [1.0, 0.0, 1.0, 7.0], [4.0, 0.0, 4.0, 7.0], [7.0, 0.0, 7.0, 7.0]][..], epsilon = 1.0e-3);
    Ok(())
}
