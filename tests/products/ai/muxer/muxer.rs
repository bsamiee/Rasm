#![feature(deref_patterns, error_reporter)]

use core::future::ready;
use core::time::Duration;
use core::{assert_matches, iter};
#[cfg(unix)]
use std::collections::BTreeMap;
use std::io;
#[cfg(unix)]
use std::path::Path;

use backon::{ConstantBuilder, Retryable as _};
use futures::future;
use itertools::Itertools as _;
use rasm_testing::scope::Scope;
use rmcp::model::{CallToolRequest, CallToolRequestParams, ErrorCode, ErrorData, ProtocolVersion};
use rmcp::object;
use rmcp::service::{ClientInitializeError, ClientLifecycleMode, PeerRequestOptions, ServiceError};
use rstest::rstest;
use serde::Deserialize;
#[cfg(unix)]
use sysinfo::UpdateKind;
use sysinfo::{Process, ProcessRefreshKind, ProcessesToUpdate, System};
use tokio::sync::mpsc::error::TryRecvError;
use validated::Validated;

use self::daemon::{Daemon, Server};
use self::errors::TestError;
use self::session::Session;

// --- [MODULES] -------------------------------------------------------------------------

mod daemon;
mod errors;
mod session;

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
#[serde(tag = "_tag")]
enum Failure {
    Down { cause: Vec<Cause>, next: String },
}

#[derive(Debug, Deserialize)]
#[serde(tag = "_tag")]
enum Cause {
    Exited {
        status: String,
        stderr: Vec<String>,
    },
    #[serde(other)]
    Other,
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [ROUTING]

#[tokio::test(flavor = "multi_thread")]
async fn racing_sessions_share_one_server_per_declared_key() -> Result<(), Scope> {
    Daemon::run(&[], &[], async |daemon| {
        let endpoint = daemon.endpoint(&[], &[])?;
        let raced = future::join_all(iter::repeat_with(|| endpoint("", ClientLifecycleMode::Initialize)).take(8)).await.into_iter().collect::<Validated<Vec<_>, _>>().ok()?;
        let observed = future::join_all(raced.iter().map(Session::pid)).await.into_iter().collect::<Validated<Vec<_>, _>>().ok()?;
        assert!(observed.iter().all_equal(), "eight sessions opened at once reach one server process: {observed:?}");
        assert_matches!(daemon.state().await?.as_slice(), [Server { starts: 1, .. }], "the shared server starts once");

        let pid = async |tag| {
            let tagged = daemon.endpoint(&[], &[("FIXTURE_TAG", tag)])?;
            let session = tagged("", ClientLifecycleMode::Initialize).await?;
            let pid = session.pid().await;
            session.client.cancel().await?;
            pid
        };
        let distinct = future::join_all([pid("one"), pid("two")]).await.into_iter().collect::<Validated<Vec<_>, _>>().ok()?;
        let keyed = iter::once(observed[0]).chain(distinct).collect_vec();
        assert!(keyed.iter().all_unique(), "routes for distinct declared values have distinct processes: {keyed:?}");

        Session::close_all(raced).await
    })
    .await
}

#[rstest]
#[case::current_protocol([].as_slice(), ProtocolVersion::LATEST, Ok("new".to_owned()))]
#[case::legacy_protocol(["--speaks", "legacy"].as_slice(), ProtocolVersion::LATEST_WITH_INITIALIZE, Err(ErrorCode::METHOD_NOT_FOUND))]
#[tokio::test(flavor = "multi_thread")]
async fn sessions_of_either_lifecycle_reach_servers_of_either_lifecycle(
    #[case] arguments: &[&str],
    #[case] protocol: ProtocolVersion,
    #[case] answered: Result<String, ErrorCode>,
) -> Result<(), Scope> {
    Daemon::run(&[], &[], async |daemon| {
        let endpoint = daemon.endpoint(arguments, &[])?;
        let modern = ClientLifecycleMode::Auto { preferred_versions: vec![ProtocolVersion::LATEST], legacy_version: None };
        let mut legacy = endpoint("old", ClientLifecycleMode::Initialize).await?;
        let current = endpoint("new", modern).await?;
        assert_eq!(legacy.pid().await?, current.pid().await?, "{protocol} server: sessions of both lifecycles share one process");

        assert_eq!(legacy.call("ask", object!({ "question": "who" })).await?, "old", "{protocol} server: the initialize session answers its own question");
        let asked = match current.call("ask", object!({ "question": "who" })).await {
            Ok(answer) => Ok(Ok(answer)),
            Err(TestError::Service(ServiceError::McpError(refused))) => Ok(Err(refused.code)),
            Err(failed) => Err(failed),
        }?;
        assert_eq!(asked, answered, "{protocol} server: the discover session answers an input-required result, and a server request finds no session to ask");
        legacy.slow(100, 2).await?;

        let spoken = daemon.state().await?.into_iter().filter(|served| served.arguments == arguments).map(|served| served.protocol).collect_vec();
        assert_eq!(spoken, [Some(protocol)], "the state report names the protocol the server speaks");

        Session::close_all([legacy, current]).await
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn server_requests_progress_and_cancellation_reach_the_calling_session() -> Result<(), Scope> {
    Daemon::run(&[], &[], async |daemon| {
        let endpoint = daemon.endpoint(&[], &[])?;
        let (left, right) = future::join(endpoint("left", ClientLifecycleMode::Initialize), endpoint("right", ClientLifecycleMode::Initialize)).await;
        let (mut left, mut right) = Validated::from(left).map2(right.into(), |left, right| (left, right)).ok()?;

        let answers = (left.call("ask", object!({ "question": "who" })).await?, right.call("ask", object!({ "question": "who" })).await?);
        assert_eq!(answers, ("left".to_owned(), "right".to_owned()), "each question reaches the session whose call is open");

        left.slow(200, 4).await?;
        assert_eq!(right.progress.try_recv(), Err(TryRecvError::Empty), "progress reaches the calling session alone");

        let slow = CallToolRequest::new(CallToolRequestParams::new("slow").with_arguments(object!({ "millis": 60_000, "steps": 1 })));
        let open = right.client.send_cancellable_request(slow.into(), PeerRequestOptions::no_options()).await?;
        daemon.calls(1).await?;
        open.cancel(None).await?;
        daemon.calls(0).await?;
        assert_eq!(right.call("echo", object!({ "text": "after" })).await?, "after", "the cancelling session stays usable");

        Session::close_all([left, right]).await
    })
    .await
}

// --- [LIFECYCLE]

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn server_starts_with_the_login_environment_under_declared_values() -> Result<(), Scope> {
    const DAEMON: [(&str, &str); 4] = [("FIXTURE_TAG", "held"), ("TRACEPARENT", "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"), ("SHELL", "/fixture/shell"), ("LOGNAME", "fixture")];
    Daemon::run(&[], &DAEMON, async |daemon| {
        let account = nix::unistd::User::from_uid(nix::unistd::Uid::effective())?.ok_or_else(|| io::Error::other("effective user has no login account"))?;
        let endpoint = daemon.endpoint(&[], &[("DECLARED", "stated")])?;
        let session = endpoint("", ClientLifecycleMode::Initialize).await?;
        let pid = session.pid().await?;

        let mut seen = System::new()?;
        seen.refresh_processes_specifics(ProcessesToUpdate::Some(&[pid]), true, ProcessRefreshKind::nothing().with_cwd(UpdateKind::Always).with_environ(UpdateKind::Always));
        let process = seen.process(pid).ok_or_else(|| io::Error::other(format!("server process {pid} exited")))?;
        let environment = BTreeMap::from_iter(process.environ().iter().filter_map(|entry| entry.to_str()?.split_once('=')));
        let held = |name: &str| environment.get(name).copied().map(Path::new);
        assert_eq!([held("FIXTURE_TAG"), held("TRACEPARENT")], [None, None], "the daemon's own variables stay out");
        assert_eq!([held("SHELL"), held("LOGNAME")], [Some(account.shell.as_path()), Some(Path::new(&account.name))], "the account's login values replace the daemon's");
        assert_eq!([held("PWD"), process.cwd()], [Some(daemon.root.as_std_path()); 2], "the login shell runs in the server's directory");
        assert_eq!([held("HOME"), held("DECLARED")], [Some(daemon.root.as_std_path()), Some(Path::new("stated"))], "declared values stand over login values");

        session.client.cancel().await?;
        Ok(())
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn failed_start_reports_its_cause_and_backs_off() -> Result<(), Scope> {
    Daemon::run(&[], &[], async |daemon| {
        let endpoint = daemon.endpoint(&["--fail-start"], &[])?;
        let refusal = async || -> Result<ErrorData, TestError> {
            match endpoint("", ClientLifecycleMode::Initialize).await {
                Ok(session) => {
                    session.client.cancel().await?;
                    Err(io::Error::other("server accepted initialization after refusing to start").into())
                }
                Err(TestError::Initialize(deref!(ClientInitializeError::JsonRpcError(refused)))) => Ok(refused),
                Err(error) => Err(error),
            }
        };

        let first = refusal().await?;
        assert_eq!(first.code, ErrorCode::INTERNAL_ERROR);
        let data = first.data.as_ref().ok_or_else(|| io::Error::other("startup refusal has no cause"))?;
        let Failure::Down { cause, next } = serde_path_to_error::deserialize(data)?;
        assert_eq!(next, "retry", "an unsent call can be retried");
        let expected_status = cfg_select! {
            unix => "exit status: 7",
            windows => "exit code: 7",
        };
        assert!(
            cause.iter().any(|cause| matches!(cause, Cause::Exited { status, stderr } if status == expected_status && stderr.iter().any(|line| line.contains("fixture refuses to start")))),
            "the refusal gives the exit status and standard error: {cause:?}"
        );

        assert_eq!(refusal().await?, first, "inside the backoff window the caller gets the stored cause");
        assert_matches!(daemon.state().await?.as_slice(), [Server { starts: 1, failures: 1, .. }], "a request inside the backoff window starts no process");
        Ok(())
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn idle_server_that_ignores_end_of_input_ends_on_the_terminate_signal() -> Result<(), Scope> {
    Daemon::run(&["--idle", "1s"], &[], async |daemon| {
        let endpoint = daemon.endpoint(&["--linger", "1m"], &[])?;
        let session = endpoint("", ClientLifecycleMode::Initialize).await?;
        let pid = session.pid().await?;
        let mut system = System::new()?;
        let generation = |seen: &mut System| {
            seen.refresh_processes_specifics(ProcessesToUpdate::Some(&[pid]), true, ProcessRefreshKind::nothing());
            seen.process(pid).map(Process::start_time)
        };
        let started = generation(&mut system);

        (|| {
            ready(match generation(&mut system) {
                None => Ok(()),
                current if current != started => Ok(()),
                _ => Err(io::Error::other(format!("idle server {pid} is still running"))),
            })
        })
        .retry(ConstantBuilder::new().with_delay(Duration::from_millis(50)).with_max_times(200))
        .await?;

        session.client.cancel().await?;
        Ok(())
    })
    .await
}
