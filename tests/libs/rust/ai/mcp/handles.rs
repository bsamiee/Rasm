use core::time::Duration;
use core::{assert_matches, mem};
use std::collections::{BTreeMap, BTreeSet};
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

#[derive(Debug, Clone, PartialEq, Eq)]
enum Return {
    None,
    Closed(Option<u32>),
    Drained(BTreeMap<Uuid, u32>),
}

#[derive(Debug, Clone)]
struct HandleModel {
    live: BTreeMap<u8, u32>,
    ended: BTreeSet<u8>,
    returned: Return,
}

struct HandleModelRef;

impl ReferenceStateMachine for HandleModelRef {
    type State = HandleModel;
    type Transition = Step;

    fn init_state() -> BoxedStrategy<Self::State> {
        Just(HandleModel {
            live: BTreeMap::new(),
            ended: BTreeSet::new(),
            returned: Return::None,
        })
        .boxed()
    }

    fn transitions(_: &Self::State) -> BoxedStrategy<Self::Transition> {
        prop_oneof![
            4 => (0_u8..8, 0_u32..1000).prop_map(|(key, value)| Step::Hold(key, value)),
            4 => (0_u8..8).prop_map(Step::Get),
            3 => (0_u8..8).prop_map(Step::Close),
            1 => Just(Step::Drain),
        ]
        .boxed()
    }

    fn apply(mut state: Self::State, transition: &Self::Transition) -> Self::State {
        state.returned = match *transition {
            Step::Hold(key, value) => {
                state.live.insert(key, value);
                Return::None
            }
            Step::Get(_) => Return::None,
            Step::Close(key) => {
                let closed = state.live.remove(&key);
                state.ended.extend(closed.map(|_| key));
                Return::Closed(closed)
            }
            Step::Drain => Return::Drained(
                mem::take(&mut state.live)
                    .into_iter()
                    .map(|(key, value)| (uuid_of(key), value))
                    .collect(),
            ),
        };
        state
    }
}

struct LiveHandles {
    runtime: Runtime,
    handles: Arc<Handles<Uuid, u32>>,
}

struct HandlesHarness;

fn uuid_of(key: u8) -> Uuid {
    Uuid::from_u128(u128::from(key) + 1)
}

impl StateMachineTest for HandlesHarness {
    type SystemUnderTest = LiveHandles;
    type Reference = HandleModelRef;

    #[expect(
        clippy::expect_used,
        reason = "StateMachineTest::init_test is infallible and constructs a paused test runtime"
    )]
    fn init_test(_: &HandleModel) -> Self::SystemUnderTest {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .start_paused(true)
            .build()
            .expect("paused tokio runtime");
        let handles = runtime
            .block_on(async { Handles::new(SignedDuration::from_hours(1), TaskTracker::new()) });
        LiveHandles { runtime, handles }
    }

    fn apply(
        state: Self::SystemUnderTest,
        ref_state: &HandleModel,
        transition: Step,
    ) -> Self::SystemUnderTest {
        let returned = state.runtime.block_on(async {
            match transition {
                Step::Hold(key, value) => {
                    state.handles.hold(uuid_of(key), value);
                    Return::None
                }
                Step::Get(key) => {
                    let got = state.handles.get(uuid_of(key));
                    match (ref_state.live.get(&key), ref_state.ended.contains(&key)) {
                        (Some(&expected), _) => assert_matches!(got, Ok(val) if val == expected, "live handle returns stored value"),
                        (None, true) => assert_matches!(got, Err(HandleError::Ended { by: Ending::Closed, .. }), "recently closed handle reports Ended"),
                        (None, false) => assert_matches!(got, Err(HandleError::Unknown { .. }), "unseen or evicted handle reports Unknown"),
                    }
                    Return::None
                }
                Step::Close(key) => Return::Closed(state.handles.close(uuid_of(key))),
                Step::Drain => Return::Drained(state.handles.drain().collect()),
            }
        });
        assert_eq!(
            returned, ref_state.returned,
            "close and drain return the previously held values"
        );
        state
    }

    fn check_invariants(state: &Self::SystemUnderTest, ref_state: &HandleModel) {
        let live: BTreeMap<Uuid, u32> = state.handles.list().into_iter().collect();
        let expected: BTreeMap<Uuid, u32> = ref_state
            .live
            .iter()
            .map(|(&key, &val)| (uuid_of(key), val))
            .collect();
        assert_eq!(live, expected, "live handle table matches reference model");
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test(start_paused = true)]
async fn handle_get_resets_idle_ttl_and_expires_after_exact_retention() -> Result<(), Failure> {
    let retention = SignedDuration::from_secs(10);
    let tracker = TaskTracker::new();
    let handles = Handles::<Uuid, String>::new(retention, tracker.clone());
    let key = uuid_of(1);
    handles.hold(key, "alive".to_owned());

    time::advance(Duration::from_secs(7)).await;
    assert_eq!(
        handles.get(key)?,
        "alive",
        "handle survives before retention and resets TTL"
    );

    time::advance(Duration::from_secs(7)).await;
    assert_eq!(
        handles.get(key)?,
        "alive",
        "reset TTL extends lifetime past original deadline"
    );
    assert_eq!(
        tracker.len(),
        1,
        "renewal leaves one tracked expiry even before canceled tasks could be polled"
    );

    let renewed = time::Instant::now();
    tracker.close();
    tracker.wait().await;
    assert_matches!(handles.get(key), Err(HandleError::Ended { by: Ending::Idle(dur), .. }) if dur == retention, "idle handle expires at retention");
    assert_eq!(
        renewed.elapsed(),
        retention.unsigned_abs(),
        "the replacement expiry honors the full retention interval"
    );
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn ended_history_keeps_64_most_recent_and_evicts_oldest_to_unknown() {
    let handles = Handles::<Uuid, u8>::new(SignedDuration::from_hours(1), TaskTracker::new());
    (0_u8..70).for_each(|key| {
        handles.hold(uuid_of(key), key);
        assert_eq!(
            handles.close(uuid_of(key)),
            Some(key),
            "close returns held value"
        );
    });
    (0_u8..6).for_each(|old| {
        assert_matches!(
            handles.get(uuid_of(old)),
            Err(HandleError::Unknown { .. }),
            "evicted handle {old} reports Unknown"
        )
    });
    (6_u8..70).for_each(|recent| {
        assert_matches!(
            handles.get(uuid_of(recent)),
            Err(HandleError::Ended {
                by: Ending::Closed,
                ..
            }),
            "recent handle {recent} reports Ended"
        )
    });
}

prop_state_machine! {
    #[test]
    fn handles_lifecycle_matches_bounded_reference_model(sequential 1..40 => HandlesHarness);
}
