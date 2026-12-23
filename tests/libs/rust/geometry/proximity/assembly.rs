use core::panic::Location;
use core::{assert_matches, iter};
use std::collections::BTreeMap;

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use nalgebra::{Isometry3, Point3, Translation3, UnitQuaternion, Vector3};
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::SharedShape;
use proptest::array::uniform;
use proptest::prelude::{BoxedStrategy, Just, Strategy as _};
use proptest::prop_oneof;
use proptest_state_machine::{ReferenceStateMachine, StateMachineTest, prop_state_machine};
use rasm_proximity::contacts::{Clash, Interference, clashes, separations};
use rasm_proximity::projections::{Projection, containing, project};
use rasm_proximity::rays::Hit;
use rasm_proximity::{Assembly, ProximityError, rays};
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::as_const;

use crate::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Debug, Clone)]
enum Placement {
    Set(Isometry3<f64>, SharedShape),
    Move(Isometry3<f64>),
    Remove,
}

struct AssemblyRef;

impl ReferenceStateMachine for AssemblyRef {
    type State = BTreeMap<usize, (Isometry3<f64>, SharedShape)>;
    type Transition = (usize, Placement);

    fn init_state() -> BoxedStrategy<Self::State> { Just(BTreeMap::new()).boxed() }

    fn transitions(state: &Self::State) -> BoxedStrategy<Self::Transition> {
        let shape = prop_oneof![
            uniform(0.2_f64..1.5).prop_map(|[hx, hy, hz]| SharedShape::cuboid(hx, hy, hz)),
            (0.2_f64..1.5).prop_map(SharedShape::ball),
            (0.2_f64..1.5).prop_map(|size| SharedShape::capsule_y(size * 0.5, size * 0.4)),
        ];
        let pose = || {
            (uniform(-4.0_f64..4.0), uniform(-1.5_f64..1.5))
                .prop_map(|([tx, ty, tz], [rx, ry])| Isometry3::from_parts(Translation3::new(tx, ty, tz), UnitQuaternion::from_scaled_axis(Vector3::new(rx, ry, 0.0))))
        };
        let slots = prop_oneof![0_usize..8, 40_usize..48];
        let place = (slots.clone(), pose(), shape).prop_map(|(slot, pose, shape)| (slot, Placement::Set(pose, shape)));
        let remove = (slots, Just(Placement::Remove));
        match state.keys().copied().collect::<Vec<_>>() {
            [] => prop_oneof![3 => place, 1 => remove].boxed(),
            keys => {
                let occupied = proptest::sample::select(keys);
                let move_occupied = (occupied.clone(), pose().prop_map(Placement::Move));
                prop_oneof![3 => place, 1 => remove, 2 => (occupied, Just(Placement::Remove)), 3 => move_occupied].boxed()
            }
        }
    }

    fn preconditions(state: &Self::State, (slot, placement): &Self::Transition) -> bool {
        match placement {
            Placement::Move(_) => state.contains_key(slot),
            Placement::Set(..) | Placement::Remove => true,
        }
    }

    fn apply(mut state: Self::State, (slot, placement): &Self::Transition) -> Self::State {
        match placement {
            Placement::Set(pose, shape) => state.insert(*slot, (*pose, shape.clone())),
            Placement::Move(pose) => state.insert(*slot, (*pose, state[slot].1.clone())),
            Placement::Remove => state.remove(slot),
        };
        state
    }
}

impl StateMachineTest for AssemblyRef {
    type SystemUnderTest = Assembly;
    type Reference = Self;

    #[expect(clippy::expect_used, reason = "empty assembly must construct in the model harness")]
    fn init_test(_: &<Self as ReferenceStateMachine>::State) -> Self::SystemUnderTest { Assembly::new(BvhBuildStrategy::Binned, []).expect("empty model assembly constructs") }

    #[expect(clippy::expect_used, reason = "generated placements are finite and fit the index")]
    fn apply(mut state: Self::SystemUnderTest, ref_state: &<Self as ReferenceStateMachine>::State, (slot, _): <Self as ReferenceStateMachine>::Transition) -> Self::SystemUnderTest {
        state.place([(slot, ref_state.get(&slot).cloned())]).expect("valid placement succeeds");
        state
    }

    #[expect(clippy::expect_used, reason = "model inputs are valid and state machine hooks cannot return Result")]
    fn check_invariants(state: &Self::SystemUnderTest, ref_state: &<Self as ReferenceStateMachine>::State) {
        let slots: Vec<_> = ref_state.keys().copied().collect();
        let fresh = Assembly::new(BvhBuildStrategy::Binned, ref_state.values().cloned()).expect("fresh model assembly: succeeds");
        let probes: Vec<_> = iter::chain(
            [Point3::origin(), Point3::new(1.5, -1.0, 0.5), Point3::new(-2.0, 2.5, -1.5)],
            ref_state.values().map(|(pose, _)| Point3::from(pose.translation.vector) + Vector3::new(0.04, 0.05, 0.06)),
        )
        .collect();
        let tol = as_const!(PositiveFinite, 0.25);
        let assemblies = [state, &fresh];

        let compare_projections = |got: &[Projection], want: &[Projection]| {
            got.iter().zip_eq(want).for_each(|(got, want)| {
                assert_eq!(got.element, slots[want.element], "projection elements for slots {slots:?}: {got:?} vs {want:?}");
                assert_abs_diff_eq!(got.distance, want.distance, epsilon = 1.0e-9);
                assert_abs_diff_eq!(got.point.coords.as_slice(), want.point.coords.as_slice(), epsilon = 1.0e-9);
            });
        };
        let [live_projection, fresh_projection] = assemblies.map(|assembly| project(assembly, &probes, None).expect("projection succeeds"));
        assert_eq!(live_projection.len(), probes.len());
        live_projection.iter().zip_eq(&fresh_projection).for_each(|(got, want)| {
            compare_projections(got.as_slice(), want.as_slice());
            assert_eq!(got.map(|projection| projection.subshape), want.map(|projection| projection.subshape));
        });
        let [live_containment, fresh_containment] = assemblies.map(|assembly| containing(assembly, &probes, tol).expect("containing succeeds"));
        assert_eq!(live_containment.len(), probes.len());
        live_containment.iter().zip_eq(&fresh_containment).for_each(|(got, want)| compare_projections(got, want));

        let [live_clashes, fresh_clashes] = assemblies.map(|assembly| clashes(assembly, None, tol, |_, _| true).expect("clashes succeeds"));
        let fresh_clashes = fresh_clashes.into_iter().map(|clash| Clash { left: slots[clash.left], right: slots[clash.right], ..clash });
        let pair = |clash: &Clash| (clash.left, clash.right);
        assert_eq!(live_clashes.into_iter().sorted_by_key(pair).as_slice(), fresh_clashes.sorted_by_key(pair).as_slice(), "clashes differ for slots {slots:?}");
        let [live_separations, fresh_separations] = assemblies.map(|assembly| separations(assembly, None, None, |_, _| true).expect("separations succeeds"));
        let distance = |clash: Clash| match clash.interference {
            Interference::Contact { dist, .. } => dist.max(0.0),
            Interference::Nested { .. } => 0.0,
        };
        let by_left = |clash: &Clash| clash.left;
        live_separations.into_iter().sorted_by_key(by_left).zip_eq(fresh_separations.into_iter().sorted_by_key(by_left)).for_each(|(got, want)| {
            assert_eq!(got.left, slots[want.left]);
            assert_abs_diff_eq!(distance(got), distance(want), epsilon = 1.0e-8);
        });

        let ray_inputs = || probes.par_iter().map(|probe| (Point3::new(-10.0, probe.y, probe.z), Vector3::x_axis(), ..));
        let restore = |hit: Hit| Hit { element: slots[hit.element], ..hit };
        let [live_crossings, fresh_crossings] = assemblies.map(|assembly| rays::crossings(assembly, ray_inputs()).expect("crossings succeeds"));
        assert!(
            live_crossings.iter().eq_by(&fresh_crossings, |got, want| got.iter().copied().eq(want.iter().copied().map(restore))),
            "crossings differ for slots {slots:?}: {live_crossings:?} vs {fresh_crossings:?}"
        );
        let [live_hits, fresh_hits] = assemblies.map(|assembly| rays::hits(assembly, ray_inputs()).expect("hits succeeds"));
        assert!(live_hits.iter().copied().eq(fresh_hits.iter().map(|hit| hit.map(restore))), "hits differ for slots {slots:?}: {live_hits:?} vs {fresh_hits:?}");
        let [live_occlusion, fresh_occlusion] = assemblies.map(|assembly| rays::occluded(assembly, ray_inputs()).expect("occluded succeeds"));
        assert_eq!(live_occlusion, fresh_occlusion);

        let body = SharedShape::ball(0.15);
        let [live_sweeps, fresh_sweeps] = assemblies.map(|assembly| {
            rays::sweeps(assembly, tol, ray_inputs().map(|(probe, dir, bound)| (Isometry3::translation(probe.x, probe.y, probe.z), body.clone(), dir, bound))).expect("sweeps succeeds")
        });
        live_sweeps.into_iter().zip_eq(fresh_sweeps).for_each(|(got, want)| match (got, want) {
            (Some(got), Some(want)) => {
                assert_eq!(got.element, slots[want.element], "sweep elements for slots {slots:?}: {got:?} vs {want:?}");
                assert_abs_diff_eq!(got.time_of_impact, want.time_of_impact, epsilon = 1.0e-8);
                iter::zip(got.points, want.points).for_each(|(got, want)| assert_abs_diff_eq!(got.coords.as_slice(), want.coords.as_slice(), epsilon = 1.0e-8));
                assert_eq!((got.status, got.subshapes), (want.status, want.subshapes));
            }
            presence => assert_matches!(presence, (None, None), "sweep presence for slots {slots:?}"),
        });
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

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
    assert!(answers.into_iter().map(|entry| entry.map(|projection| projection.element)).eq([None, Some(1), None, Some(20), Some(2)]));
    Ok(())
}

prop_state_machine! {
    #![proptest_config(proptest::test_runner::Config::with_cases(64))]
    #[test]
    fn incremental_place_matches_fresh_assembly_on_every_step(sequential 1..25 => AssemblyRef);
}
