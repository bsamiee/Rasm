use core::f64::consts::{FRAC_PI_4, PI};
use core::iter;

use approx::{assert_abs_diff_eq, assert_relative_eq};
use kurbo::{Affine, BezPath, Circle, Join, PathEl, Point, Rect, Shape as _};
use linesweeper::{BinaryOp, FillRule};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::{MiterLimit, Placement, Region, Side, regions};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use crate::{Failure, TOLERANCE};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn region_distinguishes_nonzero_and_evenodd_on_nested_squares() -> Result<(), Failure> {
    let tolerance = TOLERANCE;
    let concentric = iter::chain(Rect::new(0.0, 0.0, 10.0, 10.0).to_path(1.0e-4).into_elements(), Rect::new(3.0, 3.0, 7.0, 7.0).to_path(1.0e-4).into_elements()).collect::<BezPath>();
    let nz = Region::new(concentric.clone(), FillRule::NonZero, tolerance)?;
    let eo = Region::new(concentric, FillRule::EvenOdd, tolerance)?;
    assert_abs_diff_eq!(nz.area().abs(), 100.0, epsilon = 1.0e-3);
    assert_abs_diff_eq!(eo.area().abs(), 84.0, epsilon = 1.0e-3);
    assert_eq!(eo.winding(Point::new(5.0, 5.0)), 0);
    assert_eq!(nz.winding(Point::new(5.0, 5.0)).abs(), 1);
    Ok(())
}

#[test]
fn region_as_rect_accepts_rectangles_and_refuses_non_rectangles() -> Result<(), Failure> {
    let polygon = |points: &[(f64, f64)]| -> BezPath {
        match points {
            [] => BezPath::new(),
            [first, rest @ ..] =>
                iter::once(PathEl::MoveTo(Point::from(*first))).chain(rest.iter().copied().map(Point::from).map(PathEl::LineTo)).chain(iter::once(PathEl::ClosePath)).collect(),
        }
    };
    let tolerance = TOLERANCE;
    let rect = Region::new(Rect::new(2.0, 3.0, 12.0, 8.0), FillRule::NonZero, tolerance)?;
    assert_eq!(rect.as_rect(), Some(Rect::new(2.0, 3.0, 12.0, 8.0)));

    let split_rect = Region::new(polygon(&[(0.0, 0.0), (5.0, 0.0), (10.0, 0.0), (10.0, 6.0), (0.0, 6.0)]), FillRule::NonZero, tolerance)?;
    assert_eq!(split_rect.as_rect(), Some(Rect::new(0.0, 0.0, 10.0, 6.0)));

    assert_eq!(Region::default().as_rect(), None);

    let l_shape = Region::new(polygon(&[(0.0, 0.0), (10.0, 0.0), (10.0, 4.0), (4.0, 4.0), (4.0, 10.0), (0.0, 10.0)]), FillRule::NonZero, tolerance)?;
    assert_eq!(l_shape.as_rect(), None);

    let rotated = rect.transform(Placement::try_new(Affine::rotate(FRAC_PI_4))?)?;
    assert_eq!(rotated.as_rect(), None);

    let circle = Region::new(Circle::new(Point::ORIGIN, 5.0), FillRule::NonZero, tolerance)?;
    assert_eq!(circle.as_rect(), None);

    let holed = iter::chain(Rect::new(0.0, 0.0, 10.0, 10.0).to_path(1.0e-4).into_elements(), Rect::new(3.0, 3.0, 7.0, 7.0).to_path(1.0e-4).into_elements()).collect::<BezPath>();
    let donut = Region::new(holed, FillRule::EvenOdd, tolerance)?;
    assert_eq!(donut.as_rect(), None);

    let two = iter::chain(Rect::new(0.0, 0.0, 2.0, 2.0).to_path(1.0e-4).into_elements(), Rect::new(5.0, 0.0, 7.0, 2.0).to_path(1.0e-4).into_elements()).collect::<BezPath>();
    let disjoint = Region::new(two, FillRule::NonZero, tolerance)?;
    assert_eq!(disjoint.as_rect(), None);

    let squash = Placement::try_new(Affine::new([1.0, 0.0, 0.0, 1.0e-200, 0.0, 0.0]))?;
    let collapsed = Region::new(Rect::new(0.0, 0.0, 10.0, 1.0), FillRule::NonZero, tolerance)?.transform(squash)?.transform(squash)?;
    assert_eq!(collapsed.as_rect(), None, "zero-area collapsed contour must not report as_rect");
    Ok(())
}

#[test]
fn rectangle_recognition_is_independent_of_its_origin() -> Result<(), Failure> {
    let rectangle = Region::new(Rect::new(0.0, 0.0, 10.0, 6.0), FillRule::NonZero, TOLERANCE)?;
    let translated = rectangle.transform(Placement::try_new(Affine::translate((1.0e14, -1.0e14)))?)?;
    assert_eq!(translated.as_rect(), Some(Rect::new(1.0e14, -1.0e14, 1.0e14 + 10.0, -1.0e14 + 6.0)));
    Ok(())
}

#[rstest]
#[case::outside_miter(Side::Outside, Join::Miter, 2.0, 196.0)]
#[case::outside_round(Side::Outside, Join::Round, 2.0, 4.0_f64.mul_add(PI, 180.0))]
#[case::outside_bevel(Side::Outside, Join::Bevel, 2.0, 188.0)]
#[case::inside_shrink(Side::Inside, Join::Miter, 2.0, 36.0)]
#[case::inside_collapse(Side::Inside, Join::Miter, 6.0, 0.0)]
fn region_offset_matches_analytical_square_areas(#[case] side: Side, #[case] join: Join, #[case] distance: f64, #[case] want_area: f64) -> Result<(), Failure> {
    let tolerance = as_const!(StrictlyPositiveFinite, 1.0e-3);
    let square = Region::new(Rect::new(0.0, 0.0, 10.0, 10.0), FillRule::NonZero, tolerance)?;
    let got = regions::offset(&square, PositiveFinite::new(distance)?, side, join, MiterLimit::DEFAULT, tolerance)?;
    assert_abs_diff_eq!(got.area().abs(), want_area, epsilon = 0.15);
    assert_eq!(got.contours.is_empty(), want_area == 0.0);
    Ok(())
}

#[test]
fn region_auto_closes_unclosed_subpaths() -> Result<(), Failure> {
    let tolerance = TOLERANCE;
    let open_tri = BezPath::from_vec(vec![PathEl::MoveTo(Point::new(0.0, 0.0)), PathEl::LineTo(Point::new(6.0, 0.0)), PathEl::LineTo(Point::new(0.0, 4.0))]);
    let region = Region::new(open_tri, FillRule::NonZero, tolerance)?;
    assert_abs_diff_eq!(region.area().abs(), 12.0, epsilon = 1.0e-3);
    Ok(())
}

#[property_test]
fn region_transform_scales_area_by_abs_determinant_and_preserves_winding_sign(
    #[strategy = -10.0_f64..10.0] tx: f64,
    #[strategy = -10.0_f64..10.0] ty: f64,
    #[strategy = -PI..PI] angle: f64,
    #[strategy = 0.25_f64..4.0] sx: f64,
    #[strategy = 0.25_f64..4.0] sy: f64,
    #[strategy = prop_oneof![Just(Affine::IDENTITY), Just(Affine::FLIP_X)]] flip: Affine,
) {
    let tolerance = TOLERANCE;
    let base = Region::new(Rect::new(0.0, 0.0, 5.0, 3.0), FillRule::NonZero, tolerance)?;
    let matrix = Affine::translate((tx, ty)) * Affine::rotate(angle) * Affine::scale_non_uniform(sx, sy) * flip;
    let placement = Placement::try_new(matrix)?;
    let moved = base.transform(placement)?;
    assert_relative_eq!(moved.area().abs(), 15.0 * sx * sy, epsilon = 1.0e-6, max_relative = 1.0e-6);
    assert_eq!(moved.area().is_sign_negative(), base.area().is_sign_negative());
    assert_eq!(moved.winding(matrix * Point::new(2.5, 1.5)), base.winding(Point::new(2.5, 1.5)));
    assert_eq!(moved.winding(matrix * Point::new(7.0, 4.0)), 0);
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
    let tolerance = TOLERANCE;
    let first = Region::new(rect_a, FillRule::NonZero, tolerance)?;
    let second = Region::new(rect_b, FillRule::NonZero, tolerance)?;
    let union_ab = regions::boolean(&first, [&second], BinaryOp::Union, tolerance)?;
    let union_ba = regions::boolean(&second, [&first], BinaryOp::Union, tolerance)?;
    let inter_ab = regions::boolean(&first, [&second], BinaryOp::Intersection, tolerance)?;
    let inter_ba = regions::boolean(&second, [&first], BinaryOp::Intersection, tolerance)?;
    let diff_ab = regions::boolean(&first, [&second], BinaryOp::Difference, tolerance)?;
    let diff_self = regions::boolean(&first, [&first], BinaryOp::Difference, tolerance)?;
    let overlap = rect_a.intersect(rect_b).area();
    let total = rect_a.area() + rect_b.area() - overlap;
    assert_abs_diff_eq!([union_ab, union_ba].map(|union| union.area().abs()), [total; 2], epsilon = 1.0e-2);
    assert_abs_diff_eq!([inter_ab, inter_ba].map(|intersection| intersection.area().abs()), [overlap; 2], epsilon = 1.0e-2);
    assert_abs_diff_eq!(diff_ab.area().abs(), rect_a.area() - overlap, epsilon = 1.0e-2);
    assert_eq!(diff_self.contours.len(), 0);
}
