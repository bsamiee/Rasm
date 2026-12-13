use core::f64::consts::FRAC_PI_4;

use approx::assert_abs_diff_eq;
use color::{OpaqueColor, Srgb};
use kurbo::{BezPath, Cap, Join, Line, ParamCurve as _, PathEl, Point, Rect, Shape as _};
use linesweeper::FillRule;
use nonempty_collections::nev;
use rasm_drawing::{Alignment, Color, Dashes, Deflection, Linetype, Pen, Region, Target, strokes};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::{NonNaNFinite, PositiveFinite, StrictlyPositiveFinite};
use uom::si::angle::radian;
use uom::si::f64::Angle;

use crate::{Failure, TOLERANCE};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn pen(width: PositiveFinite, cap: Cap) -> Pen { Pen { width, color: Color::Srgb(OpaqueColor::<Srgb>::new([0.0, 0.0, 0.0])), cap, join: Join::Miter, .. } }

#[rstest]
#[case::start(Some(0.0), [[0.0, 2.0], [4.0, 6.0], [8.0, 10.0]])]
#[case::offset(Some(0.5), [[0.0, 1.5], [3.5, 5.5], [7.5, 9.5]])]
#[case::center(None, [[0.5, 2.5], [4.5, 6.5], [8.5, 10.5]])]
fn dash_alignment_positions_intervals_on_an_asymmetric_span(#[case] offset: Option<f64>, #[case] expected: [[f64; 2]; 3]) -> Result<(), Failure> {
    let tolerance = TOLERANCE;
    let line = Line::new((0.0, 0.0), (11.0, 0.0)).to_path(1.0e-4);
    let alignment = offset.map(NonNaNFinite::new).transpose()?.map_or(Alignment::Center, |dash_offset| Alignment::Start { dash_offset });
    let pattern = Linetype { dashes: Dashes::try_new(nev![2.0, 2.0])?, alignment, target: Target::Model };
    let dashed = strokes::dash(&line, &pattern, tolerance);
    let got = dashed.segments().map(|piece| [piece.start().x, piece.end().x]).collect::<Vec<_>>();
    assert_abs_diff_eq!(got.as_slice(), expected.as_slice(), epsilon = 1.0e-4);
    Ok(())
}

#[test]
fn alignment_corners_splits_sharp_corners_and_joins_across_vertices() -> Result<(), Failure> {
    let tolerance = TOLERANCE;
    let square = Rect::new(0.0, 0.0, 10.0, 10.0).to_path(1.0e-4);
    let linetype = Linetype { dashes: Dashes::try_new(nev![2.0, 2.0])?, alignment: Alignment::Corners { angle: Deflection::try_new(Angle::new::<radian>(FRAC_PI_4))? }, target: Target::Model };
    let dashed = strokes::dash(&square, &linetype, tolerance);
    let corners = [Point::new(0.0, 0.0), Point::new(10.0, 0.0), Point::new(10.0, 10.0), Point::new(0.0, 10.0)];
    let has_corner = |corner: Point| dashed.elements().iter().filter_map(PathEl::end_point).any(|pt| pt.distance(corner) < 1.0e-3);
    assert!(corners.into_iter().all(has_corner), "every square corner must be covered by a dash");
    assert_abs_diff_eq!(dashed.perimeter(1.0e-4), 20.0, epsilon = 1.0e-4);
    Ok(())
}

#[test]
fn outline_expands_dots_even_when_zero_zero_pair_precedes_real_dot() -> Result<(), Failure> {
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-3);
    let line = Line::new((0.0, 0.0), (10.0, 0.0)).to_path(1.0e-3);
    let round_pen = pen(as_const!(PositiveFinite, 1.0), Cap::Round);

    let simple_dot = Linetype { dashes: Dashes::try_new(nev![0.0, 2.0])?, alignment: Alignment::Start { dash_offset: NonNaNFinite::new(0.0)? }, target: Target::Model };
    let simple_outline = strokes::outline(&line, &round_pen, Some(&simple_dot), tolerance);

    let mixed_zero = Linetype { dashes: Dashes::try_new(nev![0.0, 0.0, 0.0, 2.0])?, alignment: Alignment::Start { dash_offset: NonNaNFinite::new(0.0)? }, target: Target::Model };
    let mixed_outline = strokes::outline(&line, &round_pen, Some(&mixed_zero), tolerance);
    assert_abs_diff_eq!(mixed_outline.area().abs(), simple_outline.area().abs(), epsilon = 1.0e-3);
    assert_eq!([2.0, 4.0, 6.0, 8.0].map(|x| mixed_outline.winding(Point::new(x, 0.0)) != 0), [true; 4]);
    assert_eq!([1.0, 3.0, 5.0, 7.0, 9.0].map(|x| mixed_outline.winding(Point::new(x, 0.0))), [0; 5]);
    Ok(())
}

#[test]
fn outline_joins_corner_dashes_and_keeps_butt_caps_inside_the_open_path() -> Result<(), Failure> {
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-2);
    let path = BezPath::from_vec(vec![PathEl::MoveTo(Point::new(0.0, 0.0)), PathEl::LineTo(Point::new(10.0, 0.0)), PathEl::LineTo(Point::new(10.0, 10.0))]);
    let linetype = Linetype { dashes: Dashes::try_new(nev![3.0, 2.0])?, alignment: Alignment::Corners { angle: Deflection::try_new(Angle::new::<radian>(FRAC_PI_4))? }, target: Target::Model };
    let outlined = Region::new(strokes::outline(&path, &pen(as_const!(PositiveFinite, 1.0), Cap::Butt), Some(&linetype), tolerance), FillRule::NonZero, tolerance)?;
    assert_abs_diff_eq!(outlined.area().abs(), 12.0, epsilon = 1.0e-2);
    let inside = [Point::new(10.4, -0.4), Point::new(0.1, 0.0), Point::new(10.0, 9.9), Point::new(5.0, 0.4), Point::new(9.6, 5.0)];
    let outside = [Point::new(9.4, 0.6), Point::new(-0.1, 0.0), Point::new(10.0, 10.1), Point::new(2.5, 0.0), Point::new(10.0, 7.5)];
    assert_eq!(inside.map(|point| outlined.winding(point).abs()), [1; 5]);
    assert_eq!(outside.map(|point| outlined.winding(point)), [0; 5]);
    Ok(())
}
