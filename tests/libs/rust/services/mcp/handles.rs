use core::assert_matches;
use core::time::Duration;
use std::collections::{BTreeMap, VecDeque};
use std::sync::Arc;

use jiff::SignedDuration;
use proptest::prelude::{BoxedStrategy, Just, Strategy as _};
use proptest::prop_oneof;
use proptest_state_machine::{ReferenceStateMachine, StateMachineTest, prop_state_machine};
use rasm_mcp::{Ending, HandleError, Handles};
use tokio::runtime::Runtime;
use tokio::time;
use tokio_util::task::TaskTracker;
use uuid::Uuid;

use crate::Failure;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
enum Step {
    Hold(u8, u32),
    Get(u8),
    Close(u8),
    Drain,
}

#[derive(Debug, Clone)]
struct HandleModel {
    live: BTreeMap<u8, u32>,
    ended: VecDeque<u8>,
}

struct HandleModelRef;

impl ReferenceStateMachine for HandleModelRef {
    type State = HandleModel;
    type Transition = Step;

    fn init_state() -> BoxedStrategy<Self::State> { Just(HandleModel { live: BTreeMap::new(), ended: VecDeque::new() }).boxed() }

    fn transitions(_: &Self::State) -> BoxedStrategy<Self::Transition> {
        prop_oneof![
            4 => (0_u8..70, 0_u32..1000).prop_map(|(key, value)| Step::Hold(key, value)),
            4 => (0_u8..70).prop_map(Step::Get),
            3 => (0_u8..70).prop_map(Step::Close),
            1 => Just(Step::Drain),
        ]
        .boxed()
    }

    fn apply(mut state: Self::State, transition: &Self::Transition) -> Self::State {
        match *transition {
            Step::Hold(key, value) => {
                state.live.insert(key, value);
            }
            Step::Get(_) => {}
            Step::Close(key) => {
                if state.live.remove(&key).is_some() {
                    state.ended.push_front(key);
                    state.ended.truncate(64);
                }
            }
            Step::Drain => {
                state.live.clear();
            }
        }
        state
    }
}

struct LiveHandles {
    runtime: Runtime,
    handles: Arc<Handles<Uuid, u32>>,
}

struct HandlesHarness;

fn uuid_of(key: u8) -> Uuid { Uuid::from_u128(u128::from(key) + 1) }

fn verify_get(got: &Result<u32, HandleError<Uuid>>, ref_state: &HandleModel, key: u8) {
    match (ref_state.live.get(&key), ref_state.ended.contains(&key)) {
        (Some(&expected), _) => assert_matches!(got, Ok(val) if *val == expected, "live handle returns stored value"),
        (None, true) => assert_matches!(got, Err(HandleError::Ended { by: Ending::Closed, .. }), "recently closed handle reports Ended"),
        (None, false) => assert_matches!(got, Err(HandleError::Unknown { .. }), "unseen or evicted handle reports Unknown"),
    }
}

impl StateMachineTest for HandlesHarness {
    type SystemUnderTest = LiveHandles;
    type Reference = HandleModelRef;

    #[expect(clippy::expect_used, reason = "StateMachineTest::init_test is infallible and constructs a paused test runtime")]
    fn init_test(_: &HandleModel) -> Self::SystemUnderTest {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_time().start_paused(true).build().expect("paused tokio runtime");
        let handles = runtime.block_on(async { Handles::new(SignedDuration::from_hours(1), TaskTracker::new()) });
        LiveHandles { runtime, handles }
    }

    fn apply(state: Self::SystemUnderTest, ref_state: &HandleModel, transition: Step) -> Self::SystemUnderTest {
        state.runtime.block_on(async {
            match transition {
                Step::Hold(key, value) => state.handles.hold(uuid_of(key), value),
                Step::Get(key) => verify_get(&state.handles.get(uuid_of(key)), ref_state, key),
                Step::Close(key) => assert!(state.handles.close(uuid_of(key)).is_none() || ref_state.ended.front() == Some(&key), "closing a live handle records it at the front of ended history"),
                Step::Drain => {
                    let drained = state.handles.drain().count();
                    assert!(state.handles.list().is_empty(), "drain removes all {drained} live handles");
                }
            }
        });
        state
    }

    fn check_invariants(state: &Self::SystemUnderTest, ref_state: &HandleModel) {
        let live: BTreeMap<Uuid, u32> = state.handles.list().into_iter().collect();
        let expected: BTreeMap<Uuid, u32> = ref_state.live.iter().map(|(&key, &val)| (uuid_of(key), val)).collect();
        assert_eq!(live, expected, "live handle table matches reference model");
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test(start_paused = true)]
async fn handle_get_resets_idle_ttl_and_expires_after_exact_retention() -> Result<(), Failure> {
    let retention = SignedDuration::from_secs(10);
    let handles = Handles::<Uuid, String>::new(retention, TaskTracker::new());
    let key = uuid_of(1);
    handles.hold(key, "alive".to_owned());

    time::advance(Duration::from_secs(7)).await;
    tokio::task::yield_now().await;
    assert_eq!(handles.get(key).map_err(|_| Failure::Missing("live handle"))?, "alive", "handle survives before retention and resets TTL");

    time::advance(Duration::from_secs(7)).await;
    tokio::task::yield_now().await;
    assert_eq!(handles.get(key).map_err(|_| Failure::Missing("refreshed handle"))?, "alive", "reset TTL extends lifetime past original deadline");

    time::advance(Duration::from_secs(10)).await;
    tokio::task::yield_now().await;
    assert_matches!(handles.get(key), Err(HandleError::Ended { by: Ending::Idle(dur), .. }) if dur == retention, "idle handle expires at retention");
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn ended_history_keeps_64_most_recent_and_evicts_oldest_to_unknown() {
    let handles = Handles::<Uuid, u8>::new(SignedDuration::from_hours(1), TaskTracker::new());
    for key in 0_u8..70 {
        handles.hold(uuid_of(key), key);
        assert_eq!(handles.close(uuid_of(key)), Some(key), "close returns held value");
    }
    for old in 0_u8..6 {
        assert_matches!(handles.get(uuid_of(old)), Err(HandleError::Unknown { .. }), "evicted handle {old} reports Unknown");
    }
    for recent in 6_u8..70 {
        assert_matches!(handles.get(uuid_of(recent)), Err(HandleError::Ended { by: Ending::Closed, .. }), "recent handle {recent} reports Ended");
    }
}

prop_state_machine! {
    #[test]
    fn handles_lifecycle_matches_bounded_reference_model(sequential 1..40 => HandlesHarness);
}
