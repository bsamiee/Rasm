use core::f64::consts::{FRAC_PI_4, PI};

use approx::{assert_abs_diff_eq, assert_relative_eq};
use kurbo::{Affine, BezPath, Circle, Join, PathEl, Point, Rect, Shape as _};
use linesweeper::{BinaryOp, FillRule};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::{MiterLimit, Placement, Region, Side, Width, regions};
use rstest::rstest;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tol(value: f64) -> Result<StrictlyPositiveFinite, Failure> { Ok(StrictlyPositiveFinite::new(value)?) }

fn polygon(points: &[(f64, f64)]) -> BezPath {
    let mut iter = points.iter().copied().map(Point::from);
    let mut path = BezPath::new();
    if let Some(first) = iter.next() {
        path.move_to(first);
        for pt in iter {
            path.line_to(pt);
        }
        path.close_path();
    }
    path
}

#[test]
fn region_distinguishes_nonzero_and_evenodd_on_nested_squares() -> Result<(), Failure> {
    let tolerance = tol(1e-4)?;
    let mut concentric = Rect::new(0.0, 0.0, 10.0, 10.0).to_path(1e-4);
    concentric.extend(Rect::new(3.0, 3.0, 7.0, 7.0).to_path(1e-4));
    let nz = Region::new(concentric.clone(), FillRule::NonZero, tolerance)?;
    let eo = Region::new(concentric, FillRule::EvenOdd, tolerance)?;
    assert_abs_diff_eq!(nz.area().abs(), 100.0, epsilon = 1e-3);
    assert_abs_diff_eq!(eo.area().abs(), 84.0, epsilon = 1e-3);
    assert_eq!(eo.winding(Point::new(5.0, 5.0)), 0);
    assert_eq!(nz.winding(Point::new(5.0, 5.0)).abs(), 1);
    Ok(())
}

#[test]
fn region_as_rect_accepts_rectangles_and_refuses_non_rectangles() -> Result<(), Failure> {
    let tolerance = tol(1e-4)?;
    let rect = Region::new(Rect::new(2.0, 3.0, 12.0, 8.0), FillRule::NonZero, tolerance)?;
    assert_eq!(rect.as_rect(), Some(Rect::new(2.0, 3.0, 12.0, 8.0)));

    let split_rect = Region::new(polygon(&[(0.0, 0.0), (5.0, 0.0), (10.0, 0.0), (10.0, 6.0), (0.0, 6.0)]), FillRule::NonZero, tolerance)?;
    assert_eq!(split_rect.as_rect(), Some(Rect::new(0.0, 0.0, 10.0, 6.0)));

    assert_eq!(Region::default().as_rect(), None);

    let l_shape = Region::new(polygon(&[(0.0, 0.0), (10.0, 0.0), (10.0, 4.0), (4.0, 4.0), (4.0, 10.0), (0.0, 10.0)]), FillRule::NonZero, tolerance)?;
    assert_eq!(l_shape.as_rect(), None);

    let u_shape = Region::new(polygon(&[(0.0, 0.0), (10.0, 0.0), (10.0, 10.0), (7.0, 10.0), (7.0, 3.0), (3.0, 3.0), (3.0, 10.0), (0.0, 10.0)]), FillRule::NonZero, tolerance)?;
    assert_eq!(u_shape.as_rect(), None);

    let rotated = rect.transform(Placement::try_new(Affine::rotate(FRAC_PI_4))?)?;
    assert_eq!(rotated.as_rect(), None);

    let circle = Region::new(Circle::new(Point::ORIGIN, 5.0), FillRule::NonZero, tolerance)?;
    assert_eq!(circle.as_rect(), None);

    let mut holed = Rect::new(0.0, 0.0, 10.0, 10.0).to_path(1e-4);
    holed.extend(Rect::new(3.0, 3.0, 7.0, 7.0).to_path(1e-4));
    let donut = Region::new(holed, FillRule::EvenOdd, tolerance)?;
    assert_eq!(donut.as_rect(), None);

    let mut two = Rect::new(0.0, 0.0, 2.0, 2.0).to_path(1e-4);
    two.extend(Rect::new(5.0, 0.0, 7.0, 2.0).to_path(1e-4));
    let disjoint = Region::new(two, FillRule::NonZero, tolerance)?;
    assert_eq!(disjoint.as_rect(), None);

    let squash = Placement::try_new(Affine::new([1.0, 0.0, 0.0, 1e-200, 0.0, 0.0]))?;
    let collapsed = Region::new(Rect::new(0.0, 0.0, 10.0, 1.0), FillRule::NonZero, tolerance)?.transform(squash)?.transform(squash)?;
    assert_eq!(collapsed.as_rect(), None, "zero-area collapsed contour must not report as_rect");
    Ok(())
}

#[rstest]
#[case::outside_miter(Side::Outside, Join::Miter, 2.0, 196.0)]
#[case::outside_round(Side::Outside, Join::Round, 2.0, 4.0_f64.mul_add(PI, 180.0))]
#[case::outside_bevel(Side::Outside, Join::Bevel, 2.0, 188.0)]
#[case::inside_shrink(Side::Inside, Join::Miter, 2.0, 36.0)]
#[case::inside_collapse(Side::Inside, Join::Miter, 6.0, 0.0)]
fn region_offset_matches_analytical_square_areas(#[case] side: Side, #[case] join: Join, #[case] distance: f64, #[case] want_area: f64) -> Result<(), Failure> {
    let tolerance = tol(1e-3)?;
    let square = Region::new(Rect::new(0.0, 0.0, 10.0, 10.0), FillRule::NonZero, tolerance)?;
    let got = regions::offset(&square, Width::try_new(distance)?, side, join, MiterLimit::DEFAULT, tolerance)?;
    assert_abs_diff_eq!(got.area().abs(), want_area, epsilon = 0.15);
    if want_area == 0.0 {
        assert_eq!(got.contours().len(), 0);
    }
    Ok(())
}

#[test]
fn region_auto_closes_unclosed_subpaths() -> Result<(), Failure> {
    let tolerance = tol(1e-4)?;
    let open_tri = BezPath::from_vec(vec![PathEl::MoveTo(Point::new(0.0, 0.0)), PathEl::LineTo(Point::new(6.0, 0.0)), PathEl::LineTo(Point::new(0.0, 4.0))]);
    let region = Region::new(open_tri, FillRule::NonZero, tolerance)?;
    assert_abs_diff_eq!(region.area().abs(), 12.0, epsilon = 1e-3);
    Ok(())
}

fn check_region_transform(tx: f64, ty: f64, angle: f64, sx: f64, sy: f64, mirror: bool) -> Result<(), Failure> {
    let tolerance = StrictlyPositiveFinite::new(1e-4)?;
    let base = Region::new(Rect::new(0.0, 0.0, 5.0, 3.0), FillRule::NonZero, tolerance)?;
    let flip = if mirror { Affine::FLIP_X } else { Affine::IDENTITY };
    let matrix = Affine::translate((tx, ty)) * Affine::rotate(angle) * Affine::scale_non_uniform(sx, sy) * flip;
    let placement = Placement::try_new(matrix)?;
    let moved = base.transform(placement)?;
    let expected_area = base.area() * matrix.determinant().abs();
    assert_relative_eq!(moved.area(), expected_area, epsilon = 1e-6, max_relative = 1e-6);
    Ok(())
}

#[property_test]
fn region_transform_scales_area_by_abs_determinant_and_preserves_winding_sign(
    #[strategy = -10.0_f64..10.0] tx: f64,
    #[strategy = -10.0_f64..10.0] ty: f64,
    #[strategy = -PI..PI] angle: f64,
    #[strategy = 0.25_f64..4.0] sx: f64,
    #[strategy = 0.25_f64..4.0] sy: f64,
    mirror: bool,
) {
    if let Err(err) = check_region_transform(tx, ty, angle, sx, sy, mirror) {
        prop_assert!(false, "{err}");
    }
}

fn check_region_booleans(rect_a: Rect, rect_b: Rect) -> Result<(), Failure> {
    let tolerance = StrictlyPositiveFinite::new(1e-4)?;
    let first = Region::new(rect_a, FillRule::NonZero, tolerance)?;
    let second = Region::new(rect_b, FillRule::NonZero, tolerance)?;
    let union_ab = regions::boolean(&first, [&second], BinaryOp::Union, tolerance)?;
    let union_ba = regions::boolean(&second, [&first], BinaryOp::Union, tolerance)?;
    let inter_ab = regions::boolean(&first, [&second], BinaryOp::Intersection, tolerance)?;
    let inter_ba = regions::boolean(&second, [&first], BinaryOp::Intersection, tolerance)?;
    let diff_self = regions::boolean(&first, [&first], BinaryOp::Difference, tolerance)?;
    assert_abs_diff_eq!(union_ab.area().abs() + inter_ab.area().abs(), first.area().abs() + second.area().abs(), epsilon = 1e-2);
    assert_abs_diff_eq!(union_ab.area().abs(), union_ba.area().abs(), epsilon = 1e-2);
    assert_abs_diff_eq!(inter_ab.area().abs(), inter_ba.area().abs(), epsilon = 1e-2);
    assert_eq!(diff_self.contours().len(), 0);
    Ok(())
}

#[property_test]
fn region_booleans_obey_inclusion_exclusion_and_commutativity(
    #[strategy = -5.0_f64..5.0] ax: f64,
    #[strategy = -5.0_f64..5.0] ay: f64,
    #[strategy = 1.0_f64..6.0] aw: f64,
    #[strategy = 1.0_f64..6.0] ah: f64,
    #[strategy = -5.0_f64..5.0] bx: f64,
    #[strategy = -5.0_f64..5.0] by: f64,
    #[strategy = 1.0_f64..6.0] bw: f64,
    #[strategy = 1.0_f64..6.0] bh: f64,
) {
    let rect_a = Rect::from_origin_size((ax, ay), (aw, ah));
    let rect_b = Rect::from_origin_size((bx, by), (bw, bh));
    if let Err(err) = check_region_booleans(rect_a, rect_b) {
        prop_assert!(false, "{err}");
    }
}
