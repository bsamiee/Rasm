use core::num::NonZero;
use core::panic::Location;
use core::range::RangeInclusive;
use core::{assert_matches, iter};

use approx::{abs_diff_eq, assert_abs_diff_eq};
use fidget::context::Tree;
use fidget::render::{CancelToken, ThreadPool};
use fidget::shape::{MissingVar, ShapeBulkEvalError, ShapeVars};
use fidget::var::Var;
use nalgebra::{Isometry3, Point3, Translation3, UnitQuaternion, Vector3};
use proptest::prelude::Just;
use proptest::{prop_assert, prop_assert_eq, prop_oneof, property_test};
use rasm_implicit_modeling::expressions::{distance, shell};
use rasm_implicit_modeling::{Classification, Domain, Evaluation, Field, ImplicitError, Shape, bounds, classify, place, project, sample};
use rstest::rstest;

use crate::errors::Failure;
use crate::{at_origin, centered_domain, sphere_tree};

// --- [CONSTANTS] -----------------------------------------------------------------------

const EVALUATION: Evaluation<'static> = Evaluation { batch: NonZero::new(16).unwrap(), threads: None, .. };

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::outside(Point3::new(0.0, -4.0, 3.0), 3.0, Vector3::new(0.0, -0.8, 0.6))]
#[case::inside(Point3::new(-1.0, 0.0, 0.0), -1.0, -Vector3::x())]
#[case::surface(Point3::new(0.0, 0.0, 2.0), 0.0, Vector3::z())]
fn sphere_signed_distance_and_gradient(#[case] point: Point3<f64>, #[case] value: f64, #[case] gradient: Vector3<f64>) -> Result<(), Failure> {
    let shape = at_origin(sphere_tree(2.0));
    let scalar = sample::<f64>(&shape, &EVALUATION, [point])?;
    let differentiated = sample::<(f64, Vector3<f64>)>(&shape, &EVALUATION, [point])?;
    assert_abs_diff_eq!(scalar[0], value, epsilon = 1.0e-5);
    assert_abs_diff_eq!(differentiated[0].0, value, epsilon = 1.0e-5);
    assert_abs_diff_eq!(differentiated[0].1.as_slice(), gradient.as_slice(), epsilon = 1.0e-5);
    Ok(())
}

#[test]
fn plane_samples_follow_signed_orthogonal_distance() -> Result<(), Failure> {
    let (x, y, z) = Tree::axes();
    let normal = Vector3::new(3.0, -4.0, 12.0) / 13.0;
    let on_plane = Point3::new(1.0, -1.0, 0.5);
    let distances = [-2.5, 0.0, 3.25];
    let shape = at_origin((3.0 * x - 4.0 * y + 12.0 * z - 13.0) / 13.0_f32);
    let values = sample::<(f64, Vector3<f64>)>(&shape, &EVALUATION, distances.map(|distance| on_plane + distance * normal))?;
    assert_eq!(values.len(), distances.len());
    iter::zip(&values, distances).for_each(|((value, gradient), want)| {
        assert_abs_diff_eq!(*value, want, epsilon = 1.0e-5);
        assert_abs_diff_eq!(gradient.as_slice(), normal.as_slice(), epsilon = 1.0e-5);
    });
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(48))]
fn differentiated_sphere_matches_central_finite_differences(
    #[strategy = 0.5_f64..4.0] px: f64,
    #[strategy = -4.0_f64..4.0] py: f64,
    #[strategy = -4.0_f64..4.0] pz: f64,
) -> Result<(), proptest::test_runner::TestCaseError> {
    let point = Point3::new(px, py, pz);
    let shape = at_origin(sphere_tree(2.0));
    let step = 2.0e-3;
    let stencil = sample::<f64>(&shape, &EVALUATION, [Vector3::x(), Vector3::y(), Vector3::z()].into_iter().flat_map(|axis| [point + step * axis, point - step * axis]))?;
    let reference = Vector3::from_iterator(stencil.as_chunks::<2>().0.iter().map(|[forward, backward]| (forward - backward) / (2.0 * step)));
    let (_, gradient) = sample::<(f64, Vector3<f64>)>(&shape, &EVALUATION, [point])?[0];
    prop_assert!((gradient - reference).norm() < 3.0e-4, "gradient {gradient} disagrees with finite differences {reference}");
    Ok(())
}

#[test]
fn world_shifted_field_keeps_precision_far_from_origin() -> Result<(), Failure> {
    let origin = Point3::new(1.0e9, -2.0e9, 3.0e9);
    let shape = Shape::from(Field { origin, tree: sphere_tree(1.5) });
    let offsets = [Vector3::new(1.5, 0.0, 0.0), Vector3::new(0.0, 2.5, 0.0), Vector3::new(0.0, 0.0, -0.5)];
    let values = sample::<(f64, Vector3<f64>)>(&shape, &EVALUATION, offsets.map(|offset| origin + offset))?;
    assert_eq!(values.len(), 3);
    iter::zip(&values, [(0.0, Vector3::x()), (1.0, Vector3::y()), (-1.0, -Vector3::z())]).for_each(|((value, gradient), (want, normal))| {
        assert_abs_diff_eq!(*value, want, epsilon = 1.0e-5);
        assert_abs_diff_eq!(gradient.as_slice(), normal.as_slice(), epsilon = 1.0e-5);
    });
    Ok(())
}

#[test]
fn one_newton_step_projects_onto_plane() -> Result<(), Failure> {
    let shape = at_origin(Tree::z());
    let projected = project(&shape, &EVALUATION, 1.0e-5, NonZero::<u32>::MIN, [Point3::new(2.0, -3.0, 5.0), Point3::new(1.0, 1.0, 0.0)])?;
    assert_eq!(projected, [Some(Point3::new(2.0, -3.0, 0.0)), Some(Point3::new(1.0, 1.0, 0.0))]);
    Ok(())
}

#[rstest]
#[case::nan_tolerance(f64::NAN, Point3::new(0.0, 0.0, 5.0))]
#[case::negative_tolerance(-1.0, Point3::origin())]
fn invalid_tolerance_never_accepts_unprojected_point(#[case] tolerance: f64, #[case] point: Point3<f64>) -> Result<(), Failure> {
    let shape = at_origin(Tree::z());
    assert_eq!(project(&shape, &EVALUATION, tolerance, NonZero::<u32>::MIN, [point])?, [None]);
    Ok(())
}

#[test]
fn one_newton_step_projects_exact_sphere_radially() -> Result<(), Failure> {
    let shape = at_origin(sphere_tree(1.0));
    let projected = project(&shape, &EVALUATION, 1.0e-5, NonZero::<u32>::MIN, [Point3::new(3.0, 4.0, 0.0), Point3::new(0.0, 0.0, -0.5)])?;
    let outside = projected[0].ok_or(Location::caller())?;
    assert_abs_diff_eq!(outside.coords.as_slice(), [0.6, 0.8, 0.0].as_slice(), epsilon = 1.0e-5);
    assert_eq!(projected[1], Some(Point3::new(0.0, 0.0, -1.0)));
    Ok(())
}

#[rstest]
#[case::one_step(NonZero::<u32>::MIN, None)]
#[case::eight_steps(const { NonZero::new(8).unwrap() }, Some([1.0, 2.0, -4.0]))]
fn quadratic_projection_only_returns_converged_root(#[case] iterations: NonZero<u32>, #[case] expected: Option<[f64; 3]>) -> Result<(), Failure> {
    let shape = at_origin(Tree::x().square() - 1.0);
    let projected = project(&shape, &EVALUATION, 1.0e-5, iterations, [Point3::new(3.0, 2.0, -4.0)])?;
    let [point] = projected.as_array::<1>().ok_or(Location::caller())?;
    assert_abs_diff_eq!(point.as_ref().map(|point| point.coords.as_slice()), expected.as_ref().map(<[f64; 3]>::as_slice), epsilon = 1.0e-5);
    Ok(())
}

#[test]
fn projection_reports_original_index_when_final_step_leaves_field_domain() {
    let shape = at_origin(Tree::x().sqrt() + Tree::y());
    let points = [Point3::new(1.0, -1.0, 0.0), Point3::new(1.0, 4.0, 0.0)];
    assert_matches!(project(&shape, &EVALUATION, 1.0e-5, NonZero::<u32>::MIN, points), Err(ImplicitError::NotFinite { index: 1 }));
}

#[rstest]
#[case::inside(Point3::new(1.8, -1.2, 0.3), Point3::new(2.2, -0.8, 0.7), Classification::Inside)]
#[case::outside(Point3::new(5.0, 5.0, 5.0), Point3::new(6.0, 6.0, 6.0), Classification::Outside)]
#[case::straddling(Point3::new(1.0, -2.0, -0.5), Point3::new(3.0, 0.0, 1.5), Classification::Straddling)]
fn shifted_sphere_interval_classifies_domain(#[case] start: Point3<f64>, #[case] last: Point3<f64>, #[case] expected: Classification) -> Result<(), Failure> {
    let shape = Shape::from(Field { origin: Point3::new(2.0, -1.0, 0.5), tree: sphere_tree(1.0) });
    let domain = Domain::new(RangeInclusive { start, last }).ok_or(Location::caller())?;
    assert_eq!(classify(&shape, &EVALUATION, domain)?, expected);
    Ok(())
}

#[test]
fn octree_bounds_enclose_every_sphere_extent_within_cell_size() -> Result<(), Failure> {
    let center = Point3::new(2.0, -1.0, 0.5);
    let shape = Shape::from(Field { origin: center, tree: sphere_tree(1.0) });
    let domain = centered_domain(center, Vector3::repeat(4.0))?;
    let size = 0.25;
    let span: RangeInclusive<Point3<f64>> = bounds(&shape, &EVALUATION, size, domain)?.ok_or(Location::caller())?.into();
    let inner = center - Vector3::repeat(1.0);
    let outer = center + Vector3::repeat(1.0);
    (0..3).for_each(|axis| {
        assert!((inner[axis] - size..=inner[axis]).contains(&span.start[axis]), "axis {axis}: lower extent {}", span.start[axis]);
        assert!((outer[axis]..=outer[axis] + size).contains(&span.last[axis]), "axis {axis}: upper extent {}", span.last[axis]);
    });
    Ok(())
}

#[rstest]
#[case::enclosed(Point3::new(-0.25, -0.25, -0.25), Point3::new(0.25, 0.25, 0.25))]
#[case::disjoint(Point3::new(3.0, 4.0, 5.0), Point3::new(4.0, 5.0, 6.0))]
fn bounds_find_no_surface_in_uniform_sign_domains(#[case] start: Point3<f64>, #[case] last: Point3<f64>) -> Result<(), Failure> {
    let shape = at_origin(sphere_tree(1.0));
    let domain = Domain::new(RangeInclusive { start, last }).ok_or(Location::caller())?;
    assert_eq!(bounds(&shape, &EVALUATION, 0.25, domain)?, None);
    Ok(())
}

#[rstest]
#[case::inverted(Point3::new(1.0, 0.0, 0.0), Point3::new(0.0, 1.0, 1.0))]
#[case::zero_extent(Point3::origin(), Point3::new(0.0, 1.0, 1.0))]
#[case::nan_bound(Point3::new(f64::NAN, 0.0, 0.0), Point3::new(1.0, 1.0, 1.0))]
#[case::infinite_bound(Point3::origin(), Point3::new(f64::INFINITY, 1.0, 1.0))]
#[case::f32_overflow(Point3::origin(), Point3::new(1.0e40, 1.0, 1.0))]
fn domain_rejects_degenerate_and_non_finite_bounds(#[case] start: Point3<f64>, #[case] last: Point3<f64>) {
    assert_eq!(Domain::new(RangeInclusive { start, last }), None);
}

#[test]
fn domain_span_preserves_small_extents_at_large_world_offset() -> Result<(), Failure> {
    let start = Point3::new(1.0e15, -2.0e15, 3.0e15);
    let last = start + Vector3::new(3.0, 4.5, 5.0);
    let span: RangeInclusive<Point3<f64>> = Domain::new(RangeInclusive { start, last }).ok_or(Location::caller())?.into();
    assert_eq!((span.start, span.last), (start, last));
    Ok(())
}

#[rstest]
#[case::nonfinite_coordinate(Tree::x(), f64::NAN)]
#[case::nonfinite_field_value(Tree::x().sqrt(), -1.0)]
fn nonfinite_sample_reports_original_batch_index(#[case] tree: Tree, #[case] x: f64) {
    const INVALID_INDEX: usize = EVALUATION.batch.get() + 1;
    let points = (0..20).map(|index| {
        let coordinate = match index {
            INVALID_INDEX => x,
            finite => finite as f64,
        };
        Point3::new(coordinate, 0.0, 0.0)
    });
    assert_matches!(sample::<f64>(&at_origin(tree), &EVALUATION, points), Err(ImplicitError::NotFinite { index: INVALID_INDEX }));
}

#[test]
fn cancelled_evaluation_refuses_samples() {
    let shape = at_origin(Tree::x());
    let token = CancelToken::new();
    token.cancel();
    let evaluation = Evaluation { cancel: Some(token), ..EVALUATION };
    assert_matches!(sample::<f64>(&shape, &evaluation, [Point3::origin()]), Err(ImplicitError::Cancelled));
}

#[test]
fn missing_parameter_names_exact_unbound_variable() -> Result<(), Failure> {
    let variable = Var::new();
    let shape = at_origin(Tree::z() + Tree::from(variable));
    let missing = variable.index().ok_or(Location::caller())?;
    assert_matches!(sample::<f64>(&shape, &EVALUATION, [Point3::origin()]), Err(ImplicitError::Evaluation(ShapeBulkEvalError::MissingVar(MissingVar { var }))) if var == missing);
    let mut vars = ShapeVars::new();
    _ = vars.insert(missing, 2.5);
    let evaluation = Evaluation { vars: Some(&vars), ..EVALUATION };
    let values = sample::<f64>(&shape, &evaluation, [Point3::new(0.0, 0.0, -4.0), Point3::new(0.0, 0.0, 1.0)])?;
    assert_eq!(values, [-1.5, 3.5]);
    Ok(())
}

#[rstest]
#[case::zero(0.0)]
#[case::negative(-1.0)]
#[case::nan(f64::NAN)]
#[case::infinite(f64::INFINITY)]
#[case::too_fine(1.0e-20)]
fn bounds_rejects_unresolvable_cell_size(#[case] size: f64) -> Result<(), Failure> {
    let shape = at_origin(sphere_tree(1.0));
    let domain = centered_domain(Point3::origin(), Vector3::repeat(1.0))?;
    assert_matches!(bounds(&shape, &EVALUATION, size, domain), Err(ImplicitError::Resolution { size: given, extent: 1.0 }) if given.to_bits() == size.to_bits());
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(48))]
fn place_is_equivariant_under_rigid_isometries(
    #[strategy = (-4.0_f64..4.0, -4.0_f64..4.0, -4.0_f64..4.0)] translation: (f64, f64, f64),
    #[strategy = (-3.0_f64..3.0, -3.0_f64..3.0, -3.0_f64..3.0)] rotation: (f64, f64, f64),
    #[strategy = (-2.0_f64..2.0, -2.0_f64..2.0, -2.0_f64..2.0)] probe: (f64, f64, f64),
) -> Result<(), proptest::test_runner::TestCaseError> {
    let (x, y, z) = Tree::axes();
    let tree = (x.clone() * 1.5_f32 + y * 0.7_f32 - z * 0.4_f32).sin() + x.square() * 0.2_f32;
    let base = Field { origin: Point3::new(0.5, -0.3, 0.2), tree };
    let pose = Isometry3::from_parts(Translation3::new(translation.0, translation.1, translation.2), UnitQuaternion::from_scaled_axis(Vector3::new(rotation.0, rotation.1, rotation.2)));
    let moved = place(&base, pose);
    let point = Point3::new(probe.0, probe.1, probe.2);
    let (value, gradient) = sample::<(f64, Vector3<f64>)>(&Shape::from(base), &EVALUATION, [point])?[0];
    let (transformed_value, transformed_gradient) = sample::<(f64, Vector3<f64>)>(&Shape::from(moved), &EVALUATION, [pose * point])?[0];
    let expected_gradient = pose.rotation * gradient;
    prop_assert!((value - transformed_value).abs() < 1.0e-4, "value equivariance: {value} vs {transformed_value}");
    prop_assert!((transformed_gradient - expected_gradient).norm() < 1.0e-4, "gradient equivariance: {transformed_gradient} vs {expected_gradient}");
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn shell_order_does_not_affect_signed_band(
    #[strategy = -1.5_f32..1.5] inner: f32,
    #[strategy = prop_oneof![Just(0.0_f32), 0.1_f32..1.5]] width: f32,
) -> Result<(), proptest::test_runner::TestCaseError> {
    let outer = inner + width;
    let points = [Point3::new(0.0, 0.0, f64::from(inner) - 0.4), Point3::new(0.0, 0.0, f64::from(inner + width / 2.0)), Point3::new(0.0, 0.0, f64::from(outer) + 0.25)];
    let values = |first, second| sample::<f64>(&at_origin(shell(Tree::z(), first, second)), &EVALUATION, points);
    let forward = values(inner, outer)?;
    let reverse = values(outer, inner)?;
    prop_assert_eq!(&forward, &reverse);
    let expected = [0.4, -f64::from(width) / 2.0, 0.25];
    prop_assert!(abs_diff_eq!(forward.as_slice(), expected.as_slice(), epsilon = 1.0e-5), "shell signed distances {forward:?} vs {expected:?}");
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn taubin_distance_has_unit_gradient_on_zero_set(#[strategy = 0.5_f32..5.0] scale: f32, #[strategy = 0.0_f64..core::f64::consts::TAU] theta: f64) -> Result<(), proptest::test_runner::TestCaseError> {
    let (x, y, z) = Tree::axes();
    let quadratic = (x.square() + y.square() + z.square() - 1.0) * scale;
    let shape = at_origin(distance(quadratic, 1.0e-4_f32));
    let (sin, cos) = theta.sin_cos();
    let point = Point3::new(cos, sin, 0.0);
    let (value, gradient) = sample::<(f64, Vector3<f64>)>(&shape, &EVALUATION, [point])?[0];
    prop_assert!(value.abs() < 1.0e-4, "zero level set displaced by {value}");
    prop_assert!((gradient - point.coords).norm() < 1.0e-3, "normalized gradient {gradient} disagrees with radial unit normal {point}");
    Ok(())
}

#[test]
fn positive_distance_floor_regularizes_a_critical_point() -> Result<(), Failure> {
    let shape = at_origin(distance(Tree::x().square() - 1.0, 0.25_f32));
    assert_eq!(sample::<f64>(&shape, &EVALUATION, [Point3::origin()])?, [-4.0]);
    Ok(())
}

#[test]
fn nonpositive_distance_floor_cannot_normalize_zero_gradient() {
    let shape = at_origin(distance(Tree::x().square() - 1.0, 0.0_f32));
    assert_matches!(sample::<f64>(&shape, &EVALUATION, [Point3::origin()]), Err(ImplicitError::NotFinite { index: 0 }));
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn parallel_and_serial_batches_preserve_values_gradients_and_order(
    #[strategy = prop_oneof![Just(1_usize), Just(25), Just(26), 2_usize..25]] chunk: usize,
    #[strategy = -4.0_f64..4.0] start: f64,
) -> Result<(), proptest::test_runner::TestCaseError> {
    let (x, y, z) = Tree::axes();
    let shape = at_origin(x + 2.0 * y - 3.0 * z);
    let points: Vec<_> = (0..25).map(|index| Point3::new(f64::from(index).mul_add(0.25, start), 2.0, 1.5)).collect();
    let parallel = Evaluation { batch: NonZero::new(chunk).ok_or(Failure::Missing(Location::caller()))?, threads: Some(&ThreadPool::Global), .. };
    let serial = sample::<(f64, Vector3<f64>)>(&shape, &EVALUATION, &points)?;
    let threaded = sample::<(f64, Vector3<f64>)>(&shape, &parallel, &points)?;
    let bits = |(value, gradient): (f64, Vector3<f64>)| (value.to_bits(), gradient.map(f64::to_bits));
    prop_assert_eq!((serial.len(), threaded.len()), (points.len(), points.len()));
    iter::zip(points, iter::zip(serial, threaded)).try_for_each(|(point, (serial, threaded))| {
        prop_assert_eq!(bits(serial), bits(threaded), "sample at {}", point);
        let (value, gradient) = serial;
        let expected = point.x - 0.5;
        prop_assert!((value - expected).abs() < 1.0e-5, "sample at {point}: {value} vs {expected}");
        prop_assert_eq!(gradient, Vector3::new(1.0, 2.0, -3.0));
        Ok(())
    })
}
