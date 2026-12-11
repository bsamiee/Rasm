use core::{assert_matches, iter};
use std::collections::BTreeMap;

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use nalgebra::{Isometry3, Point3, Translation3, Unit, UnitQuaternion, Vector3};
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::SharedShape;
use proptest::prelude::{BoxedStrategy, Just, Strategy as _};
use proptest::prop_oneof;
use proptest_state_machine::{ReferenceStateMachine, StateMachineTest, prop_state_machine};
use rasm_proximity::{Assembly, Interference, ProximityError, clashes, containing, project, rays, separations};
use typed_floats::tf64::PositiveFinite;

use crate::{Failure, Missing};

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

type ModelState = BTreeMap<usize, (Isometry3<f64>, Primitive)>;

struct AssemblyRef;

impl ReferenceStateMachine for AssemblyRef {
    type State = ModelState;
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
        if state.is_empty() {
            prop_oneof![3 => place, 1 => remove].boxed()
        } else {
            let occupied = proptest::sample::select(state.keys().copied().collect::<Vec<_>>());
            let move_occupied = (occupied.clone(), pose()).prop_map(|(slot, pose)| Step::Move { slot, pose });
            prop_oneof![3 => place, 1 => remove, 2 => occupied.prop_map(Step::Remove), 3 => move_occupied].boxed()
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
            Step::Place { slot, pose, primitive } => {
                state.insert(slot, (pose, primitive));
            }
            Step::Move { slot, pose } => {
                let primitive = state[&slot].1;
                state.insert(slot, (pose, primitive));
            }
            Step::Remove(slot) => {
                state.remove(&slot);
            }
        }
        state
    }
}

struct AssemblyHarness;

impl StateMachineTest for AssemblyHarness {
    type SystemUnderTest = Assembly;
    type Reference = AssemblyRef;

    #[expect(clippy::expect_used, reason = "empty assembly must construct in the model harness")]
    fn init_test(_: &ModelState) -> Self::SystemUnderTest { Assembly::new(BvhBuildStrategy::Binned, []).expect("empty model assembly constructs") }

    #[expect(clippy::expect_used, reason = "generated placements are finite and fit the index")]
    fn apply(mut state: Self::SystemUnderTest, ref_state: &ModelState, transition: Step) -> Self::SystemUnderTest {
        let change = match transition {
            Step::Place { slot, pose, primitive } => (slot, Some((pose, primitive.to_shape()))),
            Step::Move { slot, pose } => (slot, Some((pose, ref_state[&slot].1.to_shape()))),
            Step::Remove(slot) => (slot, None),
        };
        state.place([change]).expect("valid placement succeeds");
        state
    }

    #[expect(clippy::expect_used, reason = "model inputs are valid and state machine hooks cannot return Result")]
    fn check_invariants(state: &Self::SystemUnderTest, ref_state: &ModelState) {
        let slots: Vec<_> = ref_state.keys().copied().collect();
        let fresh = Assembly::new(BvhBuildStrategy::Binned, ref_state.values().map(|&(pose, shape)| (pose, shape.to_shape()))).expect("fresh model assembly: succeeds");
        let probes: Vec<_> = iter::chain(
            [Point3::origin(), Point3::new(1.5, -1.0, 0.5), Point3::new(-2.0, 2.5, -1.5)],
            ref_state.values().map(|(pose, _)| Point3::from(pose.translation.vector) + Vector3::new(0.04, 0.05, 0.06)),
        )
        .collect();
        let tol = PositiveFinite::try_from(0.25).expect("valid radius: succeeds");
        let projected = |assembly| project(assembly, &probes, None).expect("projection succeeds");
        let live_projection = projected(state);
        let fresh_projection = projected(&fresh);
        assert_eq!(live_projection.len(), probes.len());
        assert_eq!(
            live_projection.iter().map(|entry| entry.map(|projection| projection.element)).collect::<Vec<_>>(),
            fresh_projection.iter().map(|entry| entry.map(|projection| slots[projection.element])).collect::<Vec<_>>()
        );
        for (got, want) in live_projection.into_iter().flatten().zip(fresh_projection.into_iter().flatten()) {
            assert_abs_diff_eq!(got.distance, want.distance, epsilon = 1.0e-9);
            assert_abs_diff_eq!(got.point.coords.as_slice(), want.point.coords.as_slice(), epsilon = 1.0e-9);
            assert_eq!(got.subshape, want.subshape);
        }
        let contained = |assembly| containing(assembly, &probes, tol).expect("containing succeeds");
        let live_containment = contained(state);
        let fresh_containment = contained(&fresh);
        assert_eq!(live_containment.len(), probes.len());
        assert_eq!(
            live_containment.iter().map(|group| group.iter().map(|projection| projection.element).collect::<Vec<_>>()).collect::<Vec<_>>(),
            fresh_containment.iter().map(|group| group.iter().map(|projection| slots[projection.element]).collect::<Vec<_>>()).collect::<Vec<_>>()
        );
        for (got, want) in live_containment.into_iter().flatten().zip(fresh_containment.into_iter().flatten()) {
            assert_abs_diff_eq!(got.distance, want.distance, epsilon = 1.0e-9);
            assert_abs_diff_eq!(got.point.coords.as_slice(), want.point.coords.as_slice(), epsilon = 1.0e-9);
        }
        let clashes_for = |assembly| clashes(assembly, None, tol, |_, _| true).expect("clashes succeeds");
        let fresh_clashes = clashes_for(&fresh)
            .into_iter()
            .map(|mut clash| {
                clash.left = slots[clash.left];
                clash.right = slots[clash.right];
                clash
            })
            .sorted_by_key(|clash| (clash.left, clash.right))
            .collect::<Vec<_>>();
        assert_eq!(clashes_for(state).into_iter().sorted_by_key(|clash| (clash.left, clash.right)).collect::<Vec<_>>(), fresh_clashes);
        let separations_for = |assembly| separations(assembly, None, None, |_, _| true).expect("separations succeeds");
        let distance = |clash: rasm_proximity::Clash| match clash.interference {
            Interference::Contact { dist, .. } => dist.max(0.0),
            Interference::Nested { .. } => 0.0,
        };
        let live_separations: Vec<_> = separations_for(state).into_iter().sorted_by_key(|clash| clash.left).collect();
        let fresh_separations: Vec<_> = separations_for(&fresh).into_iter().sorted_by_key(|clash| clash.left).collect();
        assert_eq!(live_separations.iter().map(|clash| clash.left).collect::<Vec<_>>(), fresh_separations.iter().map(|clash| slots[clash.left]).collect::<Vec<_>>());
        for (got, want) in iter::zip(live_separations, fresh_separations) {
            assert_abs_diff_eq!(distance(got), distance(want), epsilon = 1.0e-8);
        }
        let ray_inputs: Vec<_> = probes.iter().map(|probe| (Point3::new(-10.0, probe.y, probe.z), Unit::new_normalize(Vector3::x()), ..)).collect();
        let crossed = |assembly| rays::crossings(assembly, ray_inputs.clone()).expect("crossings succeeds");
        let fresh_crossings = crossed(&fresh)
            .into_iter()
            .map(|group| {
                group
                    .into_iter()
                    .map(|mut hit| {
                        hit.element = slots[hit.element];
                        hit
                    })
                    .collect()
            })
            .collect::<Vec<Vec<_>>>();
        assert_eq!(crossed(state), fresh_crossings);
        let hits_for = |assembly| rays::hits(assembly, ray_inputs.clone()).expect("hits succeeds");
        let fresh_hits = hits_for(&fresh)
            .into_iter()
            .map(|hit| {
                hit.map(|mut hit| {
                    hit.element = slots[hit.element];
                    hit
                })
            })
            .collect::<Vec<_>>();
        assert_eq!(hits_for(state), fresh_hits);
        let occluded_for = |assembly| rays::occluded(assembly, ray_inputs.clone()).expect("occluded succeeds");
        assert_eq!(occluded_for(state), occluded_for(&fresh));
        let sweep_inputs: Vec<_> = ray_inputs.iter().map(|&(probe, dir, bound)| (Isometry3::translation(probe.x, probe.y, probe.z), SharedShape::ball(0.15), dir, bound)).collect();
        let swept = |assembly| rays::sweeps(assembly, tol, sweep_inputs.clone()).expect("sweeps succeeds");
        let fresh_sweeps = swept(&fresh)
            .into_iter()
            .map(|entry| {
                entry.map(|mut ob| {
                    ob.element = slots[ob.element];
                    ob
                })
            })
            .collect::<Vec<_>>();
        let live_sweeps = swept(state);
        assert_eq!(
            live_sweeps.iter().map(|entry| entry.map(|obstruction| obstruction.element)).collect::<Vec<_>>(),
            fresh_sweeps.iter().map(|entry| entry.map(|obstruction| obstruction.element)).collect::<Vec<_>>()
        );
        for (got, want) in live_sweeps.into_iter().flatten().zip(fresh_sweeps.into_iter().flatten()) {
            assert_abs_diff_eq!(got.time_of_impact, want.time_of_impact, epsilon = 1.0e-8);
            assert_abs_diff_eq!(got.points[0].coords.as_slice(), want.points[0].coords.as_slice(), epsilon = 1.0e-8);
            assert_abs_diff_eq!(got.points[1].coords.as_slice(), want.points[1].coords.as_slice(), epsilon = 1.0e-8);
            assert_eq!((got.status, got.subshapes), (want.status, want.subshapes));
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn assembly_refuses_non_finite_and_overflowing_bounds() {
    let bad = Assembly::new(
        BvhBuildStrategy::Binned,
        [(Isometry3::identity(), SharedShape::ball(1.0)), (Isometry3::translation(f64::NAN, 0.0, 0.0), SharedShape::ball(1.0)), (Isometry3::translation(1.0e200, 0.0, 0.0), SharedShape::ball(1.0))],
    );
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
    let Err(errors) = rejected else {
        return Err(Failure::Missing(Missing::PlacementRefusal));
    };
    assert_matches!(errors.as_ref(), [ProximityError::Capacity { count: usize::MAX }, ProximityError::NonFinite { indices }] if indices.as_ref() == &[1, 2]);
    let retained = project(&live, &[Point3::new(3.0, 0.0, 0.0)], None)?[0].ok_or(Failure::Missing(Missing::RetainedBall))?;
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
    let answers = project(&assembly, &probes, Some(PositiveFinite::try_from(0.0)?))?;
    assert_eq!(answers.iter().map(|entry| entry.map(|projection| projection.element)).collect::<Vec<_>>(), vec![None, Some(1), None, Some(20), Some(2)]);
    Ok(())
}

prop_state_machine! {
    #![proptest_config(proptest::test_runner::Config::with_cases(64))]
    #[test]
    fn incremental_place_matches_fresh_assembly_on_every_step(sequential 1..25 => AssemblyHarness);
}
