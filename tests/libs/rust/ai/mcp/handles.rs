use core::time::Duration;
use core::{assert_matches, mem};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use jiff::SignedDuration;
use proptest::prelude::{BoxedStrategy, Just, Strategy as _};
use proptest::prop_oneof;
use proptest_state_machine::{ReferenceStateMachine, StateMachineTest, prop_state_machine};
use rasm_mcp::handles::{Ending, HandleError, Handles};
use tokio::runtime::Runtime;
use tokio::time;
use tokio_util::task::TaskTracker;
use uuid::Uuid;

use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn uuid_of(key: u8) -> Uuid { Uuid::from_u128(u128::from(key) + 1) }

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [REFERENCE_MODEL]

#[derive(Debug, Clone)]
enum Step {
    Hold(Uuid, u32),
    Get(Uuid),
    Take(Uuid),
    Drain,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Outcome {
    Value(u32),
    Missing(Uuid, Option<Ending>),
    Drained(BTreeMap<Uuid, u32>),
}

#[derive(Debug, Clone, Default)]
struct HandleModel {
    live: BTreeMap<Uuid, u32>,
    ended: BTreeSet<Uuid>,
    outcome: Option<Outcome>,
}

impl ReferenceStateMachine for HandleModel {
    type State = Self;
    type Transition = Step;

    fn init_state() -> BoxedStrategy<Self::State> { Just(Self::default()).boxed() }

    fn transitions(_: &Self::State) -> BoxedStrategy<Self::Transition> {
        let keys = (0_u8..8).prop_map(uuid_of);
        prop_oneof![
            4 => (keys.clone(), 0_u32..1000).prop_map(|(key, value)| Step::Hold(key, value)),
            4 => keys.clone().prop_map(Step::Get),
            3 => keys.prop_map(Step::Take),
            1 => Just(Step::Drain),
        ]
        .boxed()
    }

    fn apply(mut state: Self::State, transition: &Self::Transition) -> Self::State {
        let observed = |value: Option<u32>, key| value.map_or_else(|| Outcome::Missing(key, state.ended.contains(&key).then_some(Ending::Closed)), Outcome::Value);
        state.outcome = match *transition {
            Step::Hold(key, value) => {
                state.live.insert(key, value);
                None
            }
            Step::Get(key) => Some(observed(state.live.get(&key).copied(), key)),
            Step::Take(key) => {
                let taken = state.live.remove(&key);
                let observation = observed(taken, key);
                state.ended.extend(taken.map(|_| key));
                Some(observation)
            }
            Step::Drain => Some(Outcome::Drained(mem::take(&mut state.live))),
        };
        state
    }
}

// --- [SYSTEM_UNDER_TEST]

struct LiveHandles {
    runtime: Runtime,
    handles: Arc<Handles<Uuid, u32>>,
}

impl StateMachineTest for LiveHandles {
    type SystemUnderTest = Self;
    type Reference = HandleModel;

    #[expect(clippy::expect_used, reason = "StateMachineTest::init_test is infallible and constructs a paused test runtime")]
    fn init_test(_: &HandleModel) -> Self::SystemUnderTest {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_time().start_paused(true).build().expect("paused tokio runtime");
        let handles = Handles::new(SignedDuration::from_hours(1), 64, TaskTracker::new());
        Self { runtime, handles }
    }

    fn apply(state: Self::SystemUnderTest, ref_state: &HandleModel, transition: Step) -> Self::SystemUnderTest {
        let observe = |result| match result {
            Ok(value) => Some(Outcome::Value(value)),
            Err(HandleError::Ended { handle, by, .. }) => Some(Outcome::Missing(handle, Some(by))),
            Err(HandleError::Unknown { handle, .. }) => Some(Outcome::Missing(handle, None)),
        };
        let outcome = {
            let _runtime = state.runtime.enter();
            match transition {
                Step::Hold(key, value) => {
                    state.handles.hold(key, value);
                    None
                }
                Step::Get(key) => observe(state.handles.get(key)),
                Step::Take(key) => observe(state.handles.take(key)),
                Step::Drain => Some(Outcome::Drained(state.handles.drain().collect())),
            }
        };
        assert_eq!(outcome, ref_state.outcome, "{transition:?}");
        state
    }

    fn check_invariants(state: &Self::SystemUnderTest, ref_state: &HandleModel) {
        let live: BTreeMap<_, _> = state.handles.list().into_iter().collect();
        assert_eq!(live, ref_state.live, "live handle table matches reference model");
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

#[tokio::test(start_paused = true)]
async fn handle_get_resets_idle_ttl_and_expires_after_exact_retention() -> Result<(), Failure> {
    let retention = SignedDuration::from_secs(10);
    let tracker = TaskTracker::new();
    let handles = Handles::<Uuid, String>::new(retention, 1, tracker.clone());
    let key = uuid_of(1);
    handles.hold(key, "alive".to_owned());

    time::advance(Duration::from_secs(7)).await;
    assert_eq!(handles.get(key)?, "alive", "handle survives before retention and resets TTL");

    time::advance(Duration::from_secs(7)).await;
    assert_eq!(handles.get(key)?, "alive", "reset TTL extends lifetime past original deadline");
    assert_eq!(tracker.len(), 1, "renewal leaves one tracked expiry even before canceled tasks could be polled");

    let renewed = time::Instant::now();
    tracker.close();
    tracker.wait().await;
    assert_matches!(handles.get(key), Err(HandleError::Ended { by: Ending::Idle(dur), .. }) if dur == retention, "idle handle expires at retention");
    assert_eq!(renewed.elapsed(), retention.unsigned_abs(), "the replacement expiry honors the full retention interval");
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn ended_history_keeps_64_most_recent_and_evicts_oldest_to_unknown() {
    let evicted = 0_u8..6;
    let recent = evicted.end..evicted.end + 64;
    let handles = Handles::<Uuid, u8>::new(SignedDuration::from_hours(1), recent.len(), TaskTracker::new());
    evicted.clone().chain(recent.clone()).for_each(|key| {
        handles.hold(uuid_of(key), key);
        assert_matches!(handles.take(uuid_of(key)), Ok(value) if value == key, "take returns held value");
    });
    evicted.for_each(|old| assert_matches!(handles.get(uuid_of(old)), Err(HandleError::Unknown { .. }), "evicted handle {old} reports Unknown"));
    recent.for_each(|key| assert_matches!(handles.get(uuid_of(key)), Err(HandleError::Ended { by: Ending::Closed, .. }), "recent handle {key} reports Ended"));
}

prop_state_machine! {
    #[test]
    fn handles_lifecycle_matches_bounded_reference_model(sequential 1..40 => LiveHandles);
}
