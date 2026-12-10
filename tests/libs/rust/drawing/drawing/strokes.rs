use core::f64::consts::FRAC_PI_4;

use approx::assert_abs_diff_eq;
use color::{OpaqueColor, Srgb};
use kurbo::{BezPath, Cap, Join, Line, ParamCurve as _, PathEl, Point, Rect, Shape as _};
use nonempty_collections::nev;
use rasm_drawing::{Alignment, Color, Dashes, Deflection, Linetype, Pen, Target, Width, strokes};
use typed_floats::tf64::{NonNaNFinite, StrictlyPositiveFinite};

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tol(value: f64) -> Result<StrictlyPositiveFinite, Failure> { Ok(StrictlyPositiveFinite::new(value)?) }

fn pen(width: f64, cap: Cap) -> Result<Pen, Failure> {
    Ok(Pen { width: Width::try_new(width)?, color: Color::Srgb(OpaqueColor::<Srgb>::new([0.0, 0.0, 0.0])), cap, join: Join::Miter, .. })
}

#[test]
fn alignment_start_and_center_produce_expected_dash_symmetry() -> Result<(), Failure> {
    let tolerance = tol(1e-4)?;
    let line = Line::new((0.0, 0.0), (10.0, 0.0)).to_path(1e-4);
    let dashes = Dashes::try_new(nev![2.0, 2.0])?;

    let start_lt = Linetype { dashes: dashes.clone(), alignment: Alignment::Start { dash_offset: NonNaNFinite::new(0.0)? }, target: Target::Model };
    let dashed_start = strokes::dash(&line, &start_lt, tolerance);
    let start_segments = dashed_start.segments().collect::<Vec<_>>();
    assert_eq!(start_segments.len(), 3);
    assert_abs_diff_eq!(start_segments[0].start().x, 0.0, epsilon = 1e-4);
    assert_abs_diff_eq!(start_segments[0].end().x, 2.0, epsilon = 1e-4);

    let center_lt = Linetype { dashes, alignment: Alignment::Center, target: Target::Model };
    let dashed_center = strokes::dash(&line, &center_lt, tolerance);
    let center_segments = dashed_center.segments().collect::<Vec<_>>();
    let first_start = center_segments.first().ok_or(Failure::Missing("first dash"))?.start().x;
    let last_end = center_segments.last().ok_or(Failure::Missing("last dash"))?.end().x;
    assert_abs_diff_eq!(first_start, 10.0 - last_end, epsilon = 1e-4);
    Ok(())
}

#[test]
fn alignment_corners_splits_sharp_corners_and_joins_across_vertices() -> Result<(), Failure> {
    let tolerance = tol(1e-4)?;
    let square = Rect::new(0.0, 0.0, 10.0, 10.0).to_path(1e-4);
    let linetype = Linetype { dashes: Dashes::try_new(nev![2.0, 2.0])?, alignment: Alignment::Corners { angle: Deflection::try_new(FRAC_PI_4)? }, target: Target::Model };
    let pieces = strokes::phases(&square, &linetype, tolerance);
    assert_eq!(pieces.len(), 4);
    let dashed = strokes::dash(&square, &linetype, tolerance);
    let corners = [Point::new(0.0, 0.0), Point::new(10.0, 0.0), Point::new(10.0, 10.0), Point::new(0.0, 10.0)];
    let has_corner = |corner: Point| dashed.elements().iter().filter_map(PathEl::end_point).any(|pt| pt.distance(corner) < 1e-3);
    assert!(corners.into_iter().all(has_corner), "every square corner must be covered by a dash");
    Ok(())
}

#[test]
fn outline_expands_dots_even_when_zero_zero_pair_precedes_real_dot() -> Result<(), Failure> {
    let tolerance = tol(1e-3)?;
    let line = Line::new((0.0, 0.0), (10.0, 0.0)).to_path(1e-3);
    let round_pen = pen(1.0, Cap::Round)?;

    let simple_dot = Linetype { dashes: Dashes::try_new(nev![0.0, 2.0])?, alignment: Alignment::Start { dash_offset: NonNaNFinite::new(0.0)? }, target: Target::Model };
    let simple_outline = strokes::outline(&line, &round_pen, Some(&simple_dot), tolerance);
    assert!(simple_outline.area().abs() > 1.0, "simple dot pattern must render visible round caps");

    let mixed_zero = Linetype { dashes: Dashes::try_new(nev![0.0, 0.0, 0.0, 2.0])?, alignment: Alignment::Start { dash_offset: NonNaNFinite::new(0.0)? }, target: Target::Model };
    let mixed_outline = strokes::outline(&line, &round_pen, Some(&mixed_zero), tolerance);
    assert!(mixed_outline.area().abs() > 1.0, "[0, 0, 0, 2] must not collapse the real [0, 2] dot to zero area");
    Ok(())
}

#[test]
fn outline_snapshot_of_dashed_l_bend() -> Result<(), Failure> {
    let tolerance = tol(1e-2)?;
    let path = BezPath::from_vec(vec![PathEl::MoveTo(Point::new(0.0, 0.0)), PathEl::LineTo(Point::new(10.0, 0.0)), PathEl::LineTo(Point::new(10.0, 10.0))]);
    let linetype = Linetype { dashes: Dashes::try_new(nev![3.0, 2.0])?, alignment: Alignment::Corners { angle: Deflection::try_new(FRAC_PI_4)? }, target: Target::Model };
    let outlined = strokes::outline(&path, &pen(1.0, Cap::Butt)?, Some(&linetype), tolerance);
    insta::with_settings!({ prepend_module_to_snapshot => false }, {
        insta::assert_snapshot!("stroke-outline-dashed-l", outlined.to_svg());
    });
    Ok(())
}
