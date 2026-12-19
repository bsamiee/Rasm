use core::panic::Location;
use core::{assert_matches, iter};
use std::collections::BTreeMap;

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use nalgebra::{Isometry3, Point3, Translation3, UnitQuaternion, Vector3};
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::SharedShape;
use proptest::prelude::{BoxedStrategy, Just, Strategy as _};
use proptest::prop_oneof;
use proptest_state_machine::{ReferenceStateMachine, StateMachineTest, prop_state_machine};
use rasm_proximity::contacts::{Clash, Interference, clashes, separations};
use rasm_proximity::projections::{containing, project};
use rasm_proximity::rays::Hit;
use rasm_proximity::{Assembly, ProximityError, rays};
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::as_const;

use crate::Failure;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Primitive {
    Box([f64; 3]),
    Ball(f64),
    Capsule(f64),
}

impl Primitive {
    fn to_shape(self) -> SharedShape {
        match self {
            Self::Box([hx, hy, hz]) => SharedShape::cuboid(hx, hy, hz),
            Self::Ball(radius) => SharedShape::ball(radius),
            Self::Capsule(size) => SharedShape::capsule_y(size * 0.5, size * 0.4),
        }
    }
}

#[derive(Debug, Clone)]
enum Step {
    Place { slot: usize, pose: Isometry3<f64>, primitive: Primitive },
    Move { slot: usize, pose: Isometry3<f64> },
    Remove(usize),
}

struct AssemblyRef;

impl ReferenceStateMachine for AssemblyRef {
    type State = BTreeMap<usize, (Isometry3<f64>, Primitive)>;
    type Transition = Step;

    fn init_state() -> BoxedStrategy<Self::State> { Just(BTreeMap::new()).boxed() }

    fn transitions(state: &Self::State) -> BoxedStrategy<Self::Transition> {
        let primitive = prop_oneof![
            (0.2_f64..1.5, 0.2_f64..1.5, 0.2_f64..1.5).prop_map(|extents| Primitive::Box(extents.into())),
            (0.2_f64..1.5).prop_map(Primitive::Ball),
            (0.2_f64..1.5).prop_map(Primitive::Capsule),
        ];
        let pose = || {
            (-4.0_f64..4.0, -4.0_f64..4.0, -4.0_f64..4.0, -1.5_f64..1.5, -1.5_f64..1.5)
                .prop_map(|(tx, ty, tz, rx, ry)| Isometry3::from_parts(Translation3::new(tx, ty, tz), UnitQuaternion::from_scaled_axis(Vector3::new(rx, ry, 0.0))))
        };
        let slots = prop_oneof![0_usize..8, 40_usize..48];
        let place = (slots.clone(), pose(), primitive).prop_map(|(slot, pose, primitive)| Step::Place { slot, pose, primitive });
        let remove = slots.prop_map(Step::Remove);
        match state.keys().copied().collect::<Vec<_>>() {
            [] => prop_oneof![3 => place, 1 => remove].boxed(),
            keys => {
                let occupied = proptest::sample::select(keys);
                let move_occupied = (occupied.clone(), pose()).prop_map(|(slot, pose)| Step::Move { slot, pose });
                prop_oneof![3 => place, 1 => remove, 2 => occupied.prop_map(Step::Remove), 3 => move_occupied].boxed()
            }
        }
    }

    fn preconditions(state: &Self::State, transition: &Self::Transition) -> bool {
        match transition {
            Step::Move { slot, .. } => state.contains_key(slot),
            Step::Place { .. } | Step::Remove(_) => true,
        }
    }

    fn apply(mut state: Self::State, transition: &Self::Transition) -> Self::State {
        match *transition {
            Step::Place { slot, pose, primitive } => state.insert(slot, (pose, primitive)),
            Step::Move { slot, pose } => state.insert(slot, (pose, state[&slot].1)),
            Step::Remove(slot) => state.remove(&slot),
        };
        state
    }
}

impl StateMachineTest for AssemblyRef {
    type SystemUnderTest = Assembly;
    type Reference = Self;

    #[expect(clippy::expect_used, reason = "empty assembly must construct in the model harness")]
    fn init_test(_: &BTreeMap<usize, (Isometry3<f64>, Primitive)>) -> Self::SystemUnderTest { Assembly::new(BvhBuildStrategy::Binned, []).expect("empty model assembly constructs") }

    #[expect(clippy::expect_used, reason = "generated placements are finite and fit the index")]
    fn apply(mut state: Self::SystemUnderTest, ref_state: &BTreeMap<usize, (Isometry3<f64>, Primitive)>, transition: Step) -> Self::SystemUnderTest {
        let change = match transition {
            Step::Place { slot, pose, primitive } => (slot, Some((pose, primitive.to_shape()))),
            Step::Move { slot, pose } => (slot, Some((pose, ref_state[&slot].1.to_shape()))),
            Step::Remove(slot) => (slot, None),
        };
        state.place([change]).expect("valid placement succeeds");
        state
    }

    #[expect(clippy::expect_used, reason = "model inputs are valid and state machine hooks cannot return Result")]
    fn check_invariants(state: &Self::SystemUnderTest, ref_state: &BTreeMap<usize, (Isometry3<f64>, Primitive)>) {
        let slots: Vec<_> = ref_state.keys().copied().collect();
        let fresh = Assembly::new(BvhBuildStrategy::Binned, ref_state.values().map(|&(pose, shape)| (pose, shape.to_shape()))).expect("fresh model assembly: succeeds");
        let probes: Vec<_> = iter::chain(
            [Point3::origin(), Point3::new(1.5, -1.0, 0.5), Point3::new(-2.0, 2.5, -1.5)],
            ref_state.values().map(|(pose, _)| Point3::from(pose.translation.vector) + Vector3::new(0.04, 0.05, 0.06)),
        )
        .collect();
        let tol = as_const!(PositiveFinite, 0.25);
        let projected = |assembly| project(assembly, &probes, None).expect("projection succeeds");
        let [live_projection, fresh_projection] = [state, &fresh].map(projected);
        assert_eq!(live_projection.len(), probes.len());
        assert!(
            live_projection.iter().map(|entry| entry.map(|projection| projection.element)).eq(fresh_projection.iter().map(|entry| entry.map(|projection| slots[projection.element]))),
            "projection elements differ for slots {slots:?}: {live_projection:?} vs {fresh_projection:?}"
        );
        live_projection.into_iter().flatten().zip(fresh_projection.into_iter().flatten()).for_each(|(got, want)| {
            assert_abs_diff_eq!(got.distance, want.distance, epsilon = 1.0e-9);
            assert_abs_diff_eq!(got.point.coords.as_slice(), want.point.coords.as_slice(), epsilon = 1.0e-9);
            assert_eq!(got.subshape, want.subshape);
        });
        let contained = |assembly| containing(assembly, &probes, tol).expect("containing succeeds");
        let [live_containment, fresh_containment] = [state, &fresh].map(contained);
        assert_eq!(live_containment.len(), probes.len());
        assert!(
            live_containment.iter().eq_by(&fresh_containment, |got, want| got.iter().map(|entry| entry.element).eq(want.iter().map(|entry| slots[entry.element]))),
            "containment elements differ for slots {slots:?}: {live_containment:?} vs {fresh_containment:?}"
        );
        live_containment.into_iter().flatten().zip(fresh_containment.into_iter().flatten()).for_each(|(got, want)| {
            assert_abs_diff_eq!(got.distance, want.distance, epsilon = 1.0e-9);
            assert_abs_diff_eq!(got.point.coords.as_slice(), want.point.coords.as_slice(), epsilon = 1.0e-9);
        });
        let clashes_for = |assembly| clashes(assembly, None, tol, |_, _| true).expect("clashes succeeds");
        let fresh_clashes =
            clashes_for(&fresh).into_iter().map(|clash| Clash { left: slots[clash.left], right: slots[clash.right], ..clash }).sorted_by_key(|clash| (clash.left, clash.right)).collect::<Vec<_>>();
        assert_eq!(clashes_for(state).into_iter().sorted_by_key(|clash| (clash.left, clash.right)).collect::<Vec<_>>(), fresh_clashes);
        let separations_for = |assembly| separations(assembly, None, None, |_, _| true).expect("separations succeeds");
        let distance = |clash: Clash| match clash.interference {
            Interference::Contact { dist, .. } => dist.max(0.0),
            Interference::Nested { .. } => 0.0,
        };
        let live_separations: Vec<_> = separations_for(state).into_iter().sorted_by_key(|clash| clash.left).collect();
        let fresh_separations: Vec<_> = separations_for(&fresh).into_iter().sorted_by_key(|clash| clash.left).collect();
        assert_eq!(live_separations.len(), fresh_separations.len());
        iter::zip(live_separations, fresh_separations).for_each(|(got, want)| {
            assert_eq!(got.left, slots[want.left]);
            assert_abs_diff_eq!(distance(got), distance(want), epsilon = 1.0e-8);
        });
        let ray_inputs = || probes.par_iter().map(|probe| (Point3::new(-10.0, probe.y, probe.z), Vector3::x_axis(), ..));
        let restore = |hit: Hit| Hit { element: slots[hit.element], ..hit };
        let crossed = |assembly| rays::crossings(assembly, ray_inputs()).expect("crossings succeeds");
        let [live_crossings, fresh_crossings] = [state, &fresh].map(crossed);
        assert!(
            live_crossings.iter().eq_by(&fresh_crossings, |got, want| got.iter().copied().eq(want.iter().copied().map(restore))),
            "crossings differ for slots {slots:?}: {live_crossings:?} vs {fresh_crossings:?}"
        );
        let hits_for = |assembly| rays::hits(assembly, ray_inputs()).expect("hits succeeds");
        let [live_hits, fresh_hits] = [state, &fresh].map(hits_for);
        assert!(live_hits.iter().copied().eq(fresh_hits.iter().map(|hit| hit.map(restore))), "hits differ for slots {slots:?}: {live_hits:?} vs {fresh_hits:?}");
        let occluded_for = |assembly| rays::occluded(assembly, ray_inputs()).expect("occluded succeeds");
        assert_eq!(occluded_for(state), occluded_for(&fresh));
        let body = SharedShape::ball(0.15);
        let swept =
            |assembly| rays::sweeps(assembly, tol, ray_inputs().map(|(probe, dir, bound)| (Isometry3::translation(probe.x, probe.y, probe.z), body.clone(), dir, bound))).expect("sweeps succeeds");
        let [live_sweeps, fresh_sweeps] = [state, &fresh].map(swept);
        assert!(
            live_sweeps.iter().map(|entry| entry.map(|hit| hit.element)).eq(fresh_sweeps.iter().map(|entry| entry.map(|hit| slots[hit.element]))),
            "sweep elements differ for slots {slots:?}: {live_sweeps:?} vs {fresh_sweeps:?}"
        );
        live_sweeps.into_iter().flatten().zip(fresh_sweeps.into_iter().flatten()).for_each(|(got, want)| {
            assert_abs_diff_eq!(got.time_of_impact, want.time_of_impact, epsilon = 1.0e-8);
            assert_abs_diff_eq!(got.points[0].coords.as_slice(), want.points[0].coords.as_slice(), epsilon = 1.0e-8);
            assert_abs_diff_eq!(got.points[1].coords.as_slice(), want.points[1].coords.as_slice(), epsilon = 1.0e-8);
            assert_eq!((got.status, got.subshapes), (want.status, want.subshapes));
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn assembly_refuses_non_finite_and_overflowing_bounds() {
    let bad = Assembly::new(BvhBuildStrategy::Binned, [
        (Isometry3::identity(), SharedShape::ball(1.0)),
        (Isometry3::translation(f64::NAN, 0.0, 0.0), SharedShape::ball(1.0)),
        (Isometry3::translation(1.0e200, 0.0, 0.0), SharedShape::ball(1.0)),
    ]);
    assert_matches!(bad, Err(errors) if matches!(errors.as_ref(), [ProximityError::NonFinite { indices }] if indices.as_ref() == &[1, 2]));
}

#[test]
fn placement_accumulates_refusals_and_leaves_batch_unapplied() -> Result<(), Failure> {
    let mut live = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), SharedShape::ball(1.0))])?;
    let rejected = live.place([
        (0, None),
        (4, Some((Isometry3::translation(f64::INFINITY, 0.0, 0.0), SharedShape::ball(1.0)))),
        (usize::MAX, Some((Isometry3::translation(1.0e200, 0.0, 0.0), SharedShape::ball(1.0)))),
    ]);
    let errors = rejected.err().ok_or(Location::caller())?;
    assert_matches!(errors.as_ref(), [ProximityError::Capacity { count: usize::MAX }, ProximityError::NonFinite { indices }] if indices.as_ref() == &[1, 2]);
    let retained = project(&live, &[Point3::new(3.0, 0.0, 0.0)], None)?[0].ok_or(Location::caller())?;
    assert_eq!(retained.element, 0);
    assert_abs_diff_eq!(retained.distance, 2.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(retained.point.coords.as_slice(), [1.0, 0.0, 0.0].as_slice(), epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn placement_batch_obeys_sparse_indices_and_last_change_for_repeated_slot() -> Result<(), Failure> {
    let mut assembly = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), SharedShape::ball(1.0)), (Isometry3::translation(10.0, 0.0, 0.0), SharedShape::ball(1.0))])?;
    assembly.place([
        (0, None),
        (20, Some((Isometry3::translation(20.0, 0.0, 0.0), SharedShape::ball(2.0)))),
        (20, None),
        (20, Some((Isometry3::translation(30.0, 0.0, 0.0), SharedShape::ball(3.0)))),
        (2, Some((Isometry3::translation(40.0, 0.0, 0.0), SharedShape::ball(1.0)))),
    ])?;
    let probes = [Point3::origin(), Point3::new(11.0, 0.0, 0.0), Point3::new(20.0, 0.0, 0.0), Point3::new(33.0, 0.0, 0.0), Point3::new(41.0, 0.0, 0.0)];
    let answers = project(&assembly, &probes, Some(as_const!(PositiveFinite, 0.0)))?;
    assert_eq!(answers.iter().map(|entry| entry.map(|projection| projection.element)).collect::<Vec<_>>(), vec![None, Some(1), None, Some(20), Some(2)]);
    Ok(())
}

prop_state_machine! {
    #![proptest_config(proptest::test_runner::Config::with_cases(64))]
    #[test]
    fn incremental_place_matches_fresh_assembly_on_every_step(sequential 1..25 => AssemblyRef);
}
