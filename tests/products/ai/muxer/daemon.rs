use core::time::Duration;
use core::{assert_matches, iter};

use camino::Utf8Path;
use futures::{StreamExt as _, TryStreamExt as _, stream};
use mcp_muxer_tests::{Agent, Cause, Echo, FIXTURE, HarnessError, Isolated, Refusal, Refused, Slow, call, exited, reached, refusal, session};
use rasm_testing::Failure;
use rmcp::model::{CallToolRequest, ClientRequest, ErrorCode, ProtocolVersion};
use rmcp::service::{ClientLifecycleMode, PeerRequestOptions};
use rstest::rstest;
use tokio::time::{self, Instant};

use crate::{HOME, echoed, scoped, whoami};

// --- [REPLACEMENT]

#[tokio::test(flavor = "multi_thread")]
async fn daemon_exits_for_its_service_manager_once_its_executable_is_replaced() -> Result<(), Failure> {
    const CHECK: Duration = Duration::from_secs(5);
    const ENDED: Duration = Duration::from_secs(20);
    scoped(async |isolated: &Isolated| {
        let mut daemon = isolated.daemon(&[], &[]).await?;
        let started = Instant::now();
        let running = session(Agent::default(), daemon.fixture(&[], &[])?, ClientLifecycleMode::Initialize).await?;
        let staged = isolated.muxer.with_extension("new");
        fs_err::tokio::copy(&isolated.muxer, &staged).await?;
        fs_err::tokio::rename(&staged, &isolated.muxer).await?;
        time::sleep_until(started + CHECK).await;
        let (answered, ended) = tokio::join!(echoed(&running, "after"), time::timeout(ENDED, daemon.wait()));
        assert_eq!(ended??.code(), Some(0), "a request past the check interval finds the executable replaced, and the daemon exits for its service manager, the request answered {answered:?}");
        Ok(())
    })
    .await
}

// --- [STARTS]

#[tokio::test(flavor = "multi_thread")]
async fn failed_start_reports_its_cause_and_backs_off() -> Result<(), Failure> {
    scoped(async |isolated: &Isolated| {
        let daemon = isolated.daemon(&[], &[]).await?;
        let server = daemon.fixture(&["--fail-start"], &[])?;
        let first = refusal(Agent::default(), server.clone(), ClientLifecycleMode::Initialize).await?;
        let failed = |cause: &Cause| matches!(cause, Cause::Exited { status, stderr } if status == "exit status: 7" && stderr.iter().any(|line| line.contains("fixture refuses to start")));
        assert_matches!(
            &first,
            Refusal { code: ErrorCode::INTERNAL_ERROR, refused: Refused::Down { cause, sent: false, next } } if next == "retry" && cause.iter().any(failed),
            "the refusal states the exit status and stderr of the failed start"
        );
        let again = refusal(Agent::default(), server, ClientLifecycleMode::Initialize).await?;
        assert_eq!(again, first, "inside the backoff window the caller gets the stored cause, unsent, with a retry");
        let counted = Vec::from_iter(daemon.servers().await?.iter().map(|served| (served.starts, served.failures)));
        assert_eq!(counted, [(1, 1)], "the server started once, and a request inside the backoff window starts no process");
        Ok(())
    })
    .await
}

#[rstest]
#[case::initialize(ClientLifecycleMode::Initialize)]
#[case::discover_then_initialize(ClientLifecycleMode::Auto { preferred_versions: vec![ProtocolVersion::LATEST], legacy_version: Some(ProtocolVersion::LATEST_WITH_INITIALIZE) })]
#[tokio::test(flavor = "multi_thread")]
async fn program_missing_from_path_is_named_to_the_client_and_starts_once_found(#[case] lifecycle: ClientLifecycleMode) -> Result<(), Failure> {
    scoped(async |isolated: &Isolated| {
        let daemon = isolated.daemon(&[], &[]).await?;
        let searched = |path: &Utf8Path| daemon.server(FIXTURE, &[], &[("PATH", path.as_str())]);
        let missing = format!("cannot find {FIXTURE} on PATH");
        let refused = refusal(Agent::default(), searched(&isolated.root.join("empty"))?, lifecycle.clone()).await?;
        assert_matches!(
            &refused,
            Refusal { code: ErrorCode::INTERNAL_ERROR, refused: Refused::Down { cause, sent: false, next } }
                if next == "retry" && matches!(cause.as_slice(), [Cause::Exited { status, stderr }] if stderr.is_empty() && status.starts_with(&missing)),
            "the client's request is answered with the missing program"
        );
        let found = session(Agent::default(), searched(&isolated.root)?, lifecycle).await?;
        assert_eq!(echoed(&found, "found").await?, "found", "a later request whose PATH holds the program reaches its server");
        Ok(())
    })
    .await
}

// --- [SHUTDOWN]

#[tokio::test(flavor = "multi_thread")]
async fn daemon_stops_past_a_server_that_stopped_reading() -> Result<(), Failure> {
    const FLOOD: usize = 64;
    const ENDED: Duration = Duration::from_secs(15);
    scoped(async |isolated: &Isolated| {
        let mut daemon = isolated.daemon(&[], &[]).await?;
        let agent = Agent::default();
        let running = session(agent.clone(), daemon.fixture(&[], &[])?, ClientLifecycleMode::Initialize).await?;
        let sent = async |params| {
            let unsent = |source| HarnessError::Called { tool: "stall".to_owned(), source: Box::new(source) };
            running.peer().send_cancellable_request(ClientRequest::CallToolRequest(CallToolRequest::new(params)), PeerRequestOptions::no_options()).await.map_err(unsent)
        };
        let _stalled = sent(call("stall", &Slow { millis: 600_000, steps: 600 })?).await?;
        assert_eq!(reached(&agent.progress, 1).await?, 1, "the server reports its stall before it stops reading");
        let flood = iter::repeat_n(call("echo", &Echo { text: "x".repeat(16 << 10) })?, FLOOD);
        let _unread = stream::iter(flood).then(sent).try_collect::<Vec<_>>().await?;
        let held = daemon.settled(|held| held.iter().map(|served| served.calls).eq([FLOOD + 1])).await?;
        assert_eq!(Vec::from_iter(held.iter().map(|served| served.calls)), [FLOOD + 1], "every call waits on the server that reads nothing");
        assert!(daemon.terminate()?, "the daemon is signalled");
        assert_matches!(time::timeout(ENDED, daemon.wait()).await, Ok(Ok(_)), "a signalled daemon stops within its grace though its server reads nothing");
        Ok(())
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn idle_server_that_ignores_end_of_input_ends_on_the_terminate_signal() -> Result<(), Failure> {
    const ENDED: Duration = Duration::from_secs(10);
    scoped(async |isolated: &Isolated| {
        let daemon = isolated.daemon(&["--idle", "1s"], &[]).await?;
        let running = time::timeout(ENDED, session(Agent::default(), daemon.fixture(&["--linger", "1m"], &[])?, ClientLifecycleMode::Initialize)).await??;
        let server = time::timeout(ENDED, whoami(&running, HOME)).await??.pid;
        assert_matches!(time::timeout(ENDED, exited(server)).await, Ok(Ok(_)), "a server idle past its period that stays a minute past end of input ends on the signal that follows");
        Ok(())
    })
    .await
}
