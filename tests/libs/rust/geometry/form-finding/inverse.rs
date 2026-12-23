use core::range::RangeInclusive;
use core::{assert_matches, iter};

use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU32;
use nalgebra::{Isometry3, Point3, RealField, UnitQuaternion, Vector2, Vector3, matrix};
use nlopt::Algorithm;
use nonempty_collections::{NEBTreeMap, nebtm};
use num_dual::{DualNum, hessian, second_derivative};
use rasm_form_finding::inverse::{Goal, Measure, optima};
use rasm_form_finding::{Network, Node};
use rasm_optimization::nonlinear::{Optimizer, Settings};
use rasm_stats::Bounds;
use rstest::rstest;
use typed_floats::as_const;

use crate::errors::Failure;
use crate::fixtures::{nodal_residuals, star_network};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn reference_cost<T>(densities: Vector2<T>, goals: &[Goal]) -> T
where T: DualNum<Primitive = f64> + RealField + Copy {
    let (center, lengths, forces) = reference_geometry(densities);
    goals
        .iter()
        .map(|&Goal { weight, measure }| {
            let squared = match measure {
                Measure::Position { target, .. } => (center - target.map(T::from)).norm_squared(),
                Measure::Plane { plane, .. } => {
                    let normal = (plane.rotation * Vector3::z()).map(T::from);
                    (center.coords - plane.translation.vector.map(T::from)).dot(&normal).powi(2)
                }
                Measure::Length { edge, target } => (lengths[edge] - target).powi(2),
                Measure::Force { edge, target } => (forces[edge] - target).powi(2),
            };
            squared * weight
        })
        .sum()
}

fn reference_geometry<T>(densities: Vector2<T>) -> (Point3<T>, [T; 4], [T; 4])
where T: DualNum<Primitive = f64> + RealField + Copy {
    let weights = [densities.x, densities.y, densities.y, densities.x];
    let supports = TENT_SUPPORTS.map(|support| support.map(T::from));
    let weighted_supports = iter::zip(supports, weights).map(|(support, weight)| support.coords * weight).sum::<Vector3<T>>();
    let center = Point3::from((weighted_supports + TENT_LOAD.map(T::from)) / weights.into_iter().sum::<T>());
    let lengths = supports.map(|support| (center - support).norm());
    let forces = core::array::from_fn(|edge| weights[edge] * lengths[edge]);
    (center, lengths, forces)
}

// --- [FIXTURES] ------------------------------------------------------------------------

const LBFGS: Settings<'static> = Settings {
    optimizer: Optimizer {
        algorithm: Algorithm::Lbfgs,
        maxeval: BoundedU32::const_new::<400>(),
        ftol_abs: Some(as_const!(StrictlyPositiveFinite, 1.0e-14)),
        xtol_rel: Some(as_const!(StrictlyPositiveFinite, 1.0e-12)),
        ..
    },
    seed: 7,
    ..
};

const TENT_LOAD: Vector3<f64> = Vector3::new(0.4, -0.2, -3.0);
const TENT_SUPPORTS: [Point3<f64>; 4] = [Point3::new(-1.0, -1.0, 0.0), Point3::new(1.0, -1.0, 0.0), Point3::new(1.0, 1.0, 0.0), Point3::new(-1.0, 1.0, 0.0)];
const UNIFORM_TENT_CENTER: Point3<f64> = Point3::new(0.05, -0.025, -0.375);

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Group {
    Left,
    Right,
}

fn inclined_plane(center: Point3<f64>, offset: f64) -> Isometry3<f64> {
    let rotation = UnitQuaternion::from_axis_angle(&Vector3::y_axis(), 0.4);
    let translation = center.coords + rotation * Vector3::z() * offset;
    Isometry3::from_parts(translation.into(), rotation)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::position(|offset| Measure::Position { node: TENT_SUPPORTS.len(), target: UNIFORM_TENT_CENTER + Vector3::new(1.0, 0.5, 2.0) * offset }, 0.315)]
#[case::plane(|offset| Measure::Plane { node: TENT_SUPPORTS.len(), plane: inclined_plane(UNIFORM_TENT_CENTER, offset) }, 0.06)]
#[case::length(|offset| Measure::Length { edge: 0, target: 2.19375_f64.sqrt() + offset }, 0.06)]
#[case::force(|offset| Measure::Force { edge: 0, target: 2.0_f64.mul_add(2.19375_f64.sqrt(), 2.0 * offset) }, 0.24)]
fn every_measure_recovers_known_density_and_is_stationary_at_nonzero_residual(#[case] measure: fn(f64) -> Measure, #[case] expected_cost: f64) -> Result<(), Failure> {
    let goals = [(2.0, -0.1), (1.0, 0.2)].map(|(weight, offset)| Goal { weight, measure: measure(offset) });
    let network = star_network(TENT_SUPPORTS, TENT_LOAD)?;
    let bounds = Bounds::try_new(RangeInclusive { start: 0.5, last: 8.0 })?;
    let space = NEBTreeMap::new((), bounds);
    let outcomes = Failure::start_outcomes::<_, 2>(optima(&network, &goals, &space, &[(); TENT_SUPPORTS.len()], matrix![1.0, 4.5].as_view(), &LBFGS)?)?;
    outcomes.into_iter().try_for_each(|outcome| -> Result<(), Failure> {
        let optimum = outcome?;
        let density = optimum.solution.point[0];
        assert_abs_diff_eq!(density, 2.0, epsilon = 1.0e-6);
        assert_abs_diff_eq!(optimum.solution.objective, expected_cost, epsilon = 1.0e-12);
        let (cost, slope, curvature) = second_derivative(|at| reference_cost(Vector2::repeat(at), &goals), density);
        assert_abs_diff_eq!(cost, optimum.solution.objective, epsilon = 1.0e-12);
        assert_abs_diff_eq!(slope, 0.0, epsilon = 1.0e-7);
        assert!(curvature > 0.0);
        assert_abs_diff_eq!(optimum.form.positions[TENT_SUPPORTS.len()].coords.as_slice(), UNIFORM_TENT_CENTER.coords.as_slice(), epsilon = 1.0e-6);
        Ok(())
    })
}

#[test]
fn grouped_adjoint_recovers_two_independent_densities_from_mixed_measures() -> Result<(), Failure> {
    let network = star_network(TENT_SUPPORTS, TENT_LOAD)?;
    let expected_densities = Vector2::new(2.2, 3.1);
    let (center, lengths, forces) = reference_geometry(expected_densities);
    let goals = [
        Goal { weight: 3.0, measure: Measure::Position { node: TENT_SUPPORTS.len(), target: center } },
        Goal { weight: 2.0, measure: Measure::Plane { node: TENT_SUPPORTS.len(), plane: inclined_plane(center, 0.0) } },
        Goal { weight: 1.5, measure: Measure::Length { edge: 0, target: lengths[0] } },
        Goal { weight: 0.5, measure: Measure::Force { edge: 1, target: forces[1] } },
    ];
    let bounds = Bounds::try_new(RangeInclusive { start: 0.5, last: 8.0 })?;
    let space = nebtm! {Group::Left => bounds, Group::Right => bounds};
    let groups = [Group::Left, Group::Right, Group::Right, Group::Left];

    let [optimum] = Failure::start_outcomes(optima(&network, &goals, &space, &groups, matrix![1.5; 4.5].as_view(), &LBFGS)?)?;
    let optimum = optimum?;
    let densities = Vector2::new(optimum.solution.point[0], optimum.solution.point[1]);
    assert_abs_diff_eq!(densities.as_slice(), expected_densities.as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(optimum.solution.objective, 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(optimum.form.positions[TENT_SUPPORTS.len()].coords.as_slice(), center.coords.as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(optimum.form.lengths.as_slice(), lengths.as_slice(), epsilon = 1.0e-6);
    assert_abs_diff_eq!(optimum.form.forces.as_slice(), forces.as_slice(), epsilon = 1.0e-6);

    let (cost, slopes, curvature) = hessian(|at| reference_cost(at, &goals), &densities);
    assert_abs_diff_eq!(cost, optimum.solution.objective, epsilon = 1.0e-12);
    assert_abs_diff_eq!(slopes.as_slice(), [0.0; 2].as_slice(), epsilon = 1.0e-7);
    assert_matches!(curvature.cholesky(), Some(_));

    let residuals = nodal_residuals(&network, &optimum.form);
    assert_abs_diff_eq!(residuals.column(TENT_SUPPORTS.len()).norm(), 0.0, epsilon = 1.0e-10);
    residuals.column_iter().zip(&optimum.form.reactions).for_each(|(expected, actual)| {
        assert_abs_diff_eq!((expected - actual).norm(), 0.0, epsilon = 1.0e-10);
    });
    Ok(())
}

#[test]
fn collapsed_edge_goals_have_zero_directional_derivative() -> Result<(), Failure> {
    let network =
        Network::new(vec![Node::Support(Point3::origin()), Node::Support(Point3::origin()), Node::Free { position: Point3::origin(), load: Vector3::new(0.0, 0.0, -1.0) }], vec![[0, 1], [0, 2]])?;
    let goals = [Goal { weight: 1.0, measure: Measure::Position { node: 2, target: Point3::new(0.0, 0.0, -0.5) } }, Goal { weight: 1.0, measure: Measure::Length { edge: 0, target: 1.0 } }, Goal {
        weight: 1.0,
        measure: Measure::Force { edge: 0, target: 2.0 },
    }];
    let space = NEBTreeMap::new((), Bounds::try_new(RangeInclusive { start: 0.5, last: 8.0 })?);
    let [optimum] = Failure::start_outcomes(optima(&network, &goals, &space, &[(); 2], matrix![1.0].as_view(), &LBFGS)?)?;
    let optimum = optimum?;
    assert_abs_diff_eq!(optimum.solution.point[0], 2.0, epsilon = 1.0e-6);
    assert_abs_diff_eq!(optimum.solution.objective, 5.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(optimum.form.lengths[0], 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(optimum.form.forces[0], 0.0, epsilon = 1.0e-12);
    let (cost, slope, curvature) = second_derivative(|density| (density.recip() - 0.5).powi(2) + 5.0, optimum.solution.point[0]);
    assert_abs_diff_eq!(cost, optimum.solution.objective, epsilon = 1.0e-12);
    assert_abs_diff_eq!(slope, 0.0, epsilon = 1.0e-7);
    assert!(curvature > 0.0);
    Ok(())
}
