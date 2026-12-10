use core::assert_matches;
use core::num::NonZero;
use core::range::RangeInclusive;

use approx::assert_abs_diff_eq;
use fidget::context::Tree;
use fidget::render::{CancelToken, ThreadPool};
use fidget::var::Var;
use nalgebra::{Isometry3, Point3, Translation3, UnitQuaternion, Vector3};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_implicit_modeling::{Classification, Domain, Evaluation, Field, ImplicitError, Shape, bounds, classify, distance, place, project, sample, shell};
use rstest::rstest;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sphere_tree(radius: f32) -> Tree {
    let (x, y, z) = Tree::axes();
    (x.square() + y.square() + z.square()).sqrt() - radius
}

fn plane_z_tree() -> Tree {
    let (_, _, z) = Tree::axes();
    z
}

fn eval_single() -> Evaluation<'static> { Evaluation { batch: const { NonZero::new(16).unwrap() }, threads: None, .. } }

fn eval_parallel() -> Evaluation<'static> { Evaluation { batch: const { NonZero::new(8).unwrap() }, threads: Some(&ThreadPool::Global), .. } }

#[test]
fn sphere_sdf_and_gradient_match_analytic_and_finite_differences_and_1_lipschitz() -> Result<(), Failure> {
    let shape = Shape::from(Field { origin: Point3::origin(), tree: sphere_tree(2.0) });
    let points = [Point3::new(3.0, 0.0, 0.0), Point3::new(0.0, -4.0, 3.0), Point3::new(1.0, 1.0, 1.0), Point3::new(-2.0, 2.0, -1.0)];
    let evaluation = eval_single();
    let values = sample::<f64>(&shape, &evaluation, &points)?;
    let with_grad = sample::<(f64, Vector3<f64>)>(&shape, &evaluation, &points)?;
    let step = 5e-3_f64;

    for (index, &point) in points.iter().enumerate() {
        let radius = point.coords.norm();
        let expected_value = radius - 2.0;
        let expected_grad = point.coords / radius;
        assert_abs_diff_eq!(values[index], expected_value, epsilon = 1e-5);
        assert_abs_diff_eq!(with_grad[index].0, expected_value, epsilon = 1e-5);
        assert_abs_diff_eq!(with_grad[index].1.as_slice(), expected_grad.as_slice(), epsilon = 1e-5);

        let probes = [
            point + Vector3::new(step, 0.0, 0.0),
            point - Vector3::new(step, 0.0, 0.0),
            point + Vector3::new(0.0, step, 0.0),
            point - Vector3::new(0.0, step, 0.0),
            point + Vector3::new(0.0, 0.0, step),
            point - Vector3::new(0.0, 0.0, step),
        ];
        let stencil = sample::<f64>(&shape, &evaluation, &probes)?;
        let finite_diff = Vector3::new((stencil[0] - stencil[1]) / (2.0 * step), (stencil[2] - stencil[3]) / (2.0 * step), (stencil[4] - stencil[5]) / (2.0 * step));
        assert_abs_diff_eq!(with_grad[index].1.as_slice(), finite_diff.as_slice(), epsilon = 2e-4);
    }

    for (left_idx, left_pt) in points.iter().enumerate() {
        for (right_idx, right_pt) in points.iter().enumerate() {
            let diff = (values[left_idx] - values[right_idx]).abs();
            let dist = (left_pt - right_pt).norm();
            assert!(diff <= dist + 1e-5, "1-Lipschitz violated: |f(p)-f(q)|={diff} > |p-q|={dist}");
        }
    }
    Ok(())
}

#[test]
fn world_shifted_field_keeps_precision_far_from_origin() -> Result<(), Failure> {
    let origin = Point3::new(1e9, -2e9, 3e9);
    let shape = Shape::from(Field { origin, tree: sphere_tree(1.5) });
    let offsets = [Vector3::new(1.5, 0.0, 0.0), Vector3::new(0.0, 2.5, 0.0), Vector3::new(0.0, 0.0, -0.5)];
    let points: Vec<Point3<f64>> = offsets.iter().map(|offset| origin + offset).collect();
    let values = sample::<f64>(&shape, &eval_single(), &points)?;
    assert_abs_diff_eq!(values[0], 0.0, epsilon = 1e-5);
    assert_abs_diff_eq!(values[1], 1.0, epsilon = 1e-5);
    assert_abs_diff_eq!(values[2], -1.0, epsilon = 1e-5);
    Ok(())
}

#[test]
fn project_converges_in_single_iteration_for_linear_plane_and_rejects_nan_or_negative_tolerance() -> Result<(), Failure> {
    let plane = Shape::from(Field { origin: Point3::origin(), tree: plane_z_tree() });
    let evaluation = eval_single();
    let one_step = NonZero::new(1).ok_or(Failure::Missing("iterations"))?;

    let projected = project(&plane, &evaluation, 1e-5, one_step, [Point3::new(2.0, -3.0, 5.0), Point3::new(1.0, 1.0, 0.0)])?;
    let landed = projected[0].ok_or(Failure::Missing("one-step plane projection"))?;
    assert_abs_diff_eq!(landed.coords.as_slice(), [2.0, -3.0, 0.0].as_slice(), epsilon = 1e-5);
    assert_eq!(projected[1], Some(Point3::new(1.0, 1.0, 0.0)));

    let nan_tol = project(&plane, &evaluation, f64::NAN, one_step, [Point3::new(0.0, 0.0, 5.0)])?;
    assert_eq!(nan_tol, vec![None], "NaN tolerance must never accept an unprojected point");

    let neg_tol = project(&plane, &evaluation, -1.0, one_step, [Point3::new(0.0, 0.0, 0.0)])?;
    assert_eq!(neg_tol, vec![None], "negative tolerance must never converge");

    let sphere = Shape::from(Field { origin: Point3::origin(), tree: sphere_tree(1.0) });
    let many_steps = NonZero::new(8).ok_or(Failure::Missing("iterations"))?;
    let on_sphere = project(&sphere, &evaluation, 1e-5, many_steps, [Point3::new(3.0, 4.0, 0.0)])?;
    let hit = on_sphere[0].ok_or(Failure::Missing("sphere projection"))?;
    assert_abs_diff_eq!(hit.coords.as_slice(), [0.6, 0.8, 0.0].as_slice(), epsilon = 1e-4);

    let not_enough = project(&sphere, &evaluation, 1e-6, one_step, [Point3::new(3.0, 0.0, 0.0)])?;
    assert_eq!(not_enough, vec![Some(Point3::new(1.0, 0.0, 0.0))], "exact SDF sphere projects in 1 Newton step");

    let (x, y, z) = Tree::axes();
    let quadratic = Shape::from(Field { origin: Point3::origin(), tree: x.square() + y.square() + z.square() - 1.0 });
    let under_budget = project(&quadratic, &evaluation, 1e-5, one_step, [Point3::new(3.0, 0.0, 0.0)])?;
    assert_eq!(under_budget, vec![None], "quadratic field from x=3 needs more than 1 Newton step");
    Ok(())
}

#[test]
fn classify_and_bounds_locate_shifted_sphere_and_handle_empty_search() -> Result<(), Failure> {
    let shape = Shape::from(Field { origin: Point3::new(2.0, -1.0, 0.5), tree: sphere_tree(1.0) });
    let evaluation = eval_single();

    let inside = Domain::new(RangeInclusive { start: Point3::new(1.8, -1.2, 0.3), last: Point3::new(2.2, -0.8, 0.7) }).ok_or(Failure::Missing("inside domain"))?;
    let outside = Domain::new(RangeInclusive { start: Point3::new(5.0, 5.0, 5.0), last: Point3::new(6.0, 6.0, 6.0) }).ok_or(Failure::Missing("outside domain"))?;
    let straddling = Domain::new(RangeInclusive { start: Point3::new(-2.0, -5.0, -3.5), last: Point3::new(6.0, 3.0, 4.5) }).ok_or(Failure::Missing("search domain"))?;

    assert_eq!(classify(&shape, &evaluation, inside)?, Classification::Inside);
    assert_eq!(classify(&shape, &evaluation, outside)?, Classification::Outside);
    assert_eq!(classify(&shape, &evaluation, straddling)?, Classification::Straddling);

    let tight = bounds(&shape, &evaluation, 0.25, straddling)?.ok_or(Failure::Missing("sphere bounds"))?;
    let tight_span: RangeInclusive<Point3<f64>> = tight.into();
    assert!(tight_span.start.x <= 1.0 && tight_span.start.x >= 0.5, "lower x tightened near 1.0: {}", tight_span.start.x);
    assert!(tight_span.last.x >= 3.0 && tight_span.last.x <= 3.5, "upper x tightened near 3.0: {}", tight_span.last.x);

    assert_eq!(bounds(&shape, &evaluation, 0.25, outside)?, None);
    Ok(())
}

#[rstest]
#[case::inverted_domain(Point3::new(1.0, 0.0, 0.0), Point3::new(0.0, 1.0, 1.0))]
#[case::zero_extent(Point3::new(0.0, 0.0, 0.0), Point3::new(0.0, 1.0, 1.0))]
#[case::nan_bound(Point3::new(f64::NAN, 0.0, 0.0), Point3::new(1.0, 1.0, 1.0))]
fn domain_rejects_degenerate_and_non_finite_bounds(#[case] start: Point3<f64>, #[case] last: Point3<f64>) {
    assert_eq!(Domain::new(RangeInclusive { start, last }), None);
}

#[test]
fn evaluation_reports_not_finite_cancelled_missing_var_and_bad_resolution() -> Result<(), Failure> {
    let sphere = Shape::from(Field { origin: Point3::origin(), tree: sphere_tree(1.0) });
    let evaluation = eval_single();

    let bad_point = sample::<f64>(&sphere, &evaluation, [Point3::origin(), Point3::new(f64::NAN, 0.0, 0.0)]);
    assert_matches!(bad_point, Err(ImplicitError::NotFinite { index: 1 }));

    let token = CancelToken::new();
    token.cancel();
    let cancelled_eval = Evaluation { cancel: Some(token), ..eval_single() };
    assert_matches!(sample::<f64>(&sphere, &cancelled_eval, [Point3::origin()]), Err(ImplicitError::Cancelled));

    let extra_var = Var::new();
    let parameterized = Shape::from(Field { origin: Point3::origin(), tree: plane_z_tree() + Tree::from(extra_var) });
    assert_matches!(sample::<f64>(&parameterized, &evaluation, [Point3::origin()]), Err(ImplicitError::Evaluation(_)));

    let domain = Domain::new(RangeInclusive { start: Point3::new(-1.0, -1.0, -1.0), last: Point3::new(1.0, 1.0, 1.0) }).ok_or(Failure::Missing("domain"))?;
    assert_matches!(bounds(&sphere, &evaluation, 0.0, domain), Err(ImplicitError::Resolution { .. }));
    assert_matches!(bounds(&sphere, &evaluation, -1.0, domain), Err(ImplicitError::Resolution { .. }));
    assert_matches!(bounds(&sphere, &evaluation, f64::NAN, domain), Err(ImplicitError::Resolution { .. }));
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(48))]
fn place_is_equivariant_under_rigid_isometries(
    #[strategy = -4.0_f64..4.0] tx: f64,
    #[strategy = -4.0_f64..4.0] ty: f64,
    #[strategy = -4.0_f64..4.0] tz: f64,
    #[strategy = -3.0_f64..3.0] rx: f64,
    #[strategy = -3.0_f64..3.0] ry: f64,
    #[strategy = -3.0_f64..3.0] rz: f64,
    #[strategy = -2.0_f64..2.0] px: f64,
    #[strategy = -2.0_f64..2.0] py: f64,
    #[strategy = -2.0_f64..2.0] pz: f64,
) -> Result<(), TestCaseError> {
    let (x, y, z) = Tree::axes();
    let tree = (x.clone() * 1.5_f32 + y * 0.7_f32 - z * 0.4_f32).sin() + x.square() * 0.2_f32;
    let base = Field { origin: Point3::new(0.5, -0.3, 0.2), tree };
    let pose = Isometry3::from_parts(Translation3::new(tx, ty, tz), UnitQuaternion::from_scaled_axis(Vector3::new(rx, ry, rz)));
    let moved = place(&base, pose);
    let point = Point3::new(px, py, pz);
    let transformed = pose * point;
    let evaluation = eval_single();

    let (val_base, grad_base) = sample::<(f64, Vector3<f64>)>(&Shape::from(base), &evaluation, [point])
        .map_err(|err| TestCaseError::fail(format!("{err:?}")))?[0];
    let (val_moved, grad_moved) = sample::<(f64, Vector3<f64>)>(&Shape::from(moved), &evaluation, [transformed])
        .map_err(|err| TestCaseError::fail(format!("{err:?}")))?[0];
    let expected_grad = pose.rotation * grad_base;

    prop_assert!((val_base - val_moved).abs() < 1e-4, "value equivariance: {val_base} vs {val_moved}");
    prop_assert!((grad_moved - expected_grad).norm() < 1e-4, "gradient equivariance: {grad_moved:?} vs {expected_grad:?}");
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn shell_symmetry_taubin_unit_gradient_and_thread_pool_parity(
    #[strategy = -1.5_f64..1.5] inner: f64,
    #[strategy = -1.5_f64..1.5] outer: f64,
    #[strategy = 0.5_f64..5.0] scale: f64,
    #[strategy = 0.0_f64..core::f64::consts::TAU] theta: f64,
) -> Result<(), TestCaseError> {
    let base_tree = sphere_tree(1.2);
    let shell_ab = Shape::from(Field { origin: Point3::origin(), tree: shell(base_tree.clone(), inner.cast::<f32>(), outer.cast::<f32>()) });
    let shell_ba = Shape::from(Field { origin: Point3::origin(), tree: shell(base_tree, outer.cast::<f32>(), inner.cast::<f32>()) });
    let points: Vec<Point3<f64>> = (0..25).map(|idx| Point3::new(f64::from(idx).mul_add(0.15, -1.5), theta.cos(), theta.sin())).collect();

    let single_ab = sample::<f64>(&shell_ab, &eval_single(), &points).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let parallel_ab = sample::<f64>(&shell_ab, &eval_parallel(), &points).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let single_ba = sample::<f64>(&shell_ba, &eval_single(), &points).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    prop_assert_eq!(&single_ab, &parallel_ab, "single-threaded and global pool are bit-exact");
    prop_assert_eq!(&single_ab, &single_ba, "shell(f, a, b) == shell(f, b, a)");

    let (x, y, z) = Tree::axes();
    let scaled_quad = (x.square() + y.square() + z.square() - 1.0) * scale.cast::<f32>();
    let taubin = Shape::from(Field { origin: Point3::origin(), tree: distance(scaled_quad, 1e-4_f32) });
    let on_surface = Point3::new(theta.cos(), theta.sin(), 0.0);
    let (val, grad) = sample::<(f64, Vector3<f64>)>(&taubin, &eval_single(), [on_surface])
        .map_err(|err| TestCaseError::fail(format!("{err:?}")))?[0];
    prop_assert!(val.abs() < 1e-4, "zero level set preserved: {val}");
    prop_assert!((grad.norm() - 1.0).abs() < 1e-3, "Taubin distance has unit gradient on zero level set: {}", grad.norm());
    Ok(())
}
