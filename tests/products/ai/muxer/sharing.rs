#[cfg(unix)]
use core::assert_matches;
use core::iter;
use std::collections::BTreeSet;
#[cfg(unix)]
use std::ffi::OsString;
#[cfg(unix)]
use std::io;
#[cfg(unix)]
use std::path::PathBuf;

use futures::{StreamExt as _, TryStreamExt as _, future, stream};
use mcp_muxer_tests::{Agent, Ask, HarnessError, Isolated, Refusal, Refused, Slow, call, called, modern, outcome, reached, session, text};
#[cfg(unix)]
use mcp_muxer_tests::{Cause, placed, refusal};
#[cfg(unix)]
use nix::unistd::{Uid, User};
use rasm_testing::Failure;
use rmcp::model::{CallToolRequest, ClientRequest, ConstString as _, ElicitationCreateRequestMethod, ErrorCode, ProtocolVersion};
use rmcp::service::{ClientLifecycleMode, PeerRequestOptions};

use crate::{HOME, echoed, scoped, whoami};

// --- [KEYS]

#[tokio::test(flavor = "multi_thread")]
async fn sessions_share_a_server_only_under_one_key() -> Result<(), Failure> {
    scoped(async |isolated: &Isolated| {
        let daemon = isolated.daemon(&[], &[]).await?;
        let opened = async |variables: &[(&str, &str)]| session(Agent::default(), daemon.fixture(&[], variables)?, ClientLifecycleMode::Initialize).await;
        let (first, second) = (opened(&[]).await?, opened(&[]).await?);
        let (one, two) = (opened(&[("FIXTURE_TAG", "one")]).await?, opened(&[("FIXTURE_TAG", "two")]).await?);
        let shared = whoami(&first, HOME).await?.pid;
        assert_eq!(whoami(&second, HOME).await?.pid, shared, "two sessions with one key reach one server process");
        let (one, two) = (whoami(&one, HOME).await?.pid, whoami(&two, HOME).await?.pid);
        assert!(one != two && one != shared && two != shared, "a declared value is part of the key, so differing values never share: {shared} {one} {two}");
        Ok(())
    })
    .await
}

#[tokio::test(flavor = "multi_thread")]
async fn racing_first_sessions_all_share_one_server_started_once() -> Result<(), Failure> {
    scoped(async |isolated: &Isolated| {
        let daemon = isolated.daemon(&[], &[]).await?;
        let server = daemon.fixture(&[], &[])?;
        let raced = future::join_all(iter::repeat_with(|| session(Agent::default(), server.clone(), ClientLifecycleMode::Initialize)).take(8)).await;
        let opened = raced.into_iter().collect::<Result<Vec<_>, _>>()?;
        let reached = stream::iter(&opened).then(async |running| whoami(running, HOME).await.map(|seen| seen.pid)).try_collect::<BTreeSet<_>>().await?;
        assert_eq!(reached.len(), 1, "eight sessions sent at once reach one server process: {reached:?}");
        assert_eq!(Vec::from_iter(daemon.servers().await?.iter().map(|served| served.starts)), [1], "the shared server started once");
        Ok(())
    })
    .await
}

// --- [ENVIRONMENT]

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn server_starts_with_the_account_login_environment_under_declared_values_and_no_daemon_variable() -> Result<(), Failure> {
    const DAEMON: [(&str, &str); 4] = [("FIXTURE_TAG", "held"), ("TRACEPARENT", "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"), ("SHELL", "/fixture/shell"), ("LOGNAME", "fixture")];
    scoped(async |isolated: &Isolated| {
        let user = Uid::effective();
        let account = User::from_uid(user).map_err(io::Error::from)?.ok_or(HarnessError::Account { uid: user.as_raw() })?;
        let root = fs_err::tokio::canonicalize(&isolated.root).await?;
        let daemon = isolated.daemon(&[], &DAEMON).await?;
        let running = session(Agent::default(), daemon.fixture(&[], &[])?, ClientLifecycleMode::Initialize).await?;
        let seen = stream::iter(DAEMON).then(async |(name, _)| whoami(&running, name).await.map(|seen| seen.value.map(OsString::from))).try_collect::<Vec<_>>().await?;
        let login = [None, None, Some(account.shell.into_os_string()), Some(OsString::from(account.name))];
        assert_eq!(seen, login, "the daemon's variables stay out, and the shell and name are the account's");
        let placed = whoami(&running, "PWD").await?;
        assert_eq!((placed.value.map(PathBuf::from), placed.directory), (Some(root.clone()), Some(root)), "the login shell ran in the server's directory, the daemon's home folder");
        assert_eq!(whoami(&running, HOME).await?.value.as_deref(), Some(isolated.root.as_str()), "a declared value stands over the login value");
        let literal = session(Agent::default(), daemon.fixture(&[], &[("FIXTURE_TAG", "stated")])?, ClientLifecycleMode::Initialize).await?;
        assert_eq!(whoami(&literal, "FIXTURE_TAG").await?.value.as_deref(), Some("stated"), "a declared variable reaches the server as its literal");
        Ok(())
    })
    .await
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn server_whose_login_shell_cannot_start_in_its_directory_is_refused_with_the_shell_and_cause() -> Result<(), Failure> {
    scoped(async |isolated: &Isolated| {
        let user = Uid::effective();
        let account = User::from_uid(user).map_err(io::Error::from)?.ok_or(HarnessError::Account { uid: user.as_raw() })?;
        let shell = format!("{} ", account.shell.display());
        let daemon = isolated.daemon(&[], &[]).await?;
        let refused = refusal(Agent::default(), placed(daemon.fixture(&[], &[])?, &isolated.root.join("missing"))?, ClientLifecycleMode::Initialize).await?;
        assert_matches!(
            &refused,
            Refusal { code: ErrorCode::INTERNAL_ERROR, refused: Refused::Down { cause, sent: false, next } }
                if next == "retry" && matches!(cause, [Cause::Exited { status, stderr }] if stderr.is_empty() && status.starts_with(&shell)),
            "a server whose directory the login shell cannot start in is refused with the shell and its failure"
        );
        Ok(())
    })
    .await
}

// --- [LIFECYCLES]

#[tokio::test(flavor = "multi_thread")]
async fn sessions_of_either_lifecycle_reach_servers_of_either_lifecycle() -> Result<(), Failure> {
    scoped(async |isolated: &Isolated| {
        let daemon = isolated.daemon(&[], &[]).await?;
        let agent = |marker: &str| Agent { marker: marker.to_owned(), ..Agent::default() };
        let asked = || call("ask", &Ask { question: "who".to_owned() });
        let unrouted = Refusal { code: ErrorCode::METHOD_NOT_FOUND, refused: Refused::Unrouted { method: ElicitationCreateRequestMethod::VALUE.to_owned(), reason: "input-required".to_owned() } };
        let rows = [([].as_slice(), ProtocolVersion::LATEST, Ok("new".to_owned())), (["--speaks", "legacy"].as_slice(), ProtocolVersion::LATEST_WITH_INITIALIZE, Err(unrouted))];
        for (arguments, protocol, discovered) in rows {
            let (old, new, server) = (agent("old"), agent("new"), daemon.fixture(arguments, &[])?);
            let legacy = session(old.clone(), server.clone(), ClientLifecycleMode::Initialize).await?;
            let current = session(new, server, modern()).await?;
            assert_eq!(echoed(&legacy, "one").await?, "one", "{protocol} server: a session that sends initialize is answered");
            assert_eq!(echoed(&current, "two").await?, "two", "{protocol} server: a session that sends server/discover is answered");
            assert_eq!(text(&called(&legacy, asked()?).await?), "old", "{protocol} server: the initialize session answers its own input request");
            assert_eq!(outcome(&current, asked()?).await?, discovered, "{protocol} server: the discover session answers an input-required result, and a server request finds no session to ask");
            called(&legacy, call("slow", &Slow { millis: 100, steps: 2 })?).await?;
            assert_eq!(reached(&old.progress, 2).await?, 2, "{protocol} server: progress reaches the initialize session");
            let named = Vec::from_iter(daemon.servers().await?.into_iter().filter(|served| served.arguments == arguments).map(|served| served.protocol));
            assert_eq!(named, [Some(protocol.clone())], "the state report names the protocol the server speaks");
            assert_eq!(whoami(&legacy, HOME).await?.pid, whoami(&current, HOME).await?.pid, "{protocol} server: sessions of both lifecycles share one server process");
        }
        Ok(())
    })
    .await
}

// --- [ROUTING]

#[tokio::test(flavor = "multi_thread")]
async fn server_requests_progress_and_cancellation_reach_the_calling_session() -> Result<(), Failure> {
    scoped(async |isolated: &Isolated| {
        let daemon = isolated.daemon(&[], &[]).await?;
        let server = daemon.fixture(&[], &[])?;
        let agent = |marker: &str| Agent { marker: marker.to_owned(), ..Agent::default() };
        let (left, right) = (agent("left"), agent("right"));
        let one = session(left.clone(), server.clone(), ClientLifecycleMode::Initialize).await?;
        let two = session(right.clone(), server, ClientLifecycleMode::Initialize).await?;
        let asked = || call("ask", &Ask { question: "who".to_owned() });
        assert_eq!(text(&called(&one, asked()?).await?), "left", "elicitation reaches the session whose call is in flight");
        assert_eq!(text(&called(&two, asked()?).await?), "right", "elicitation reaches the other session for its own call");
        called(&one, call("slow", &Slow { millis: 200, steps: 4 })?).await?;
        assert_eq!((reached(&left.progress, 4).await?, *right.progress.borrow()), (4, 0), "progress reaches the calling session alone");
        let slow = call("slow", &Slow { millis: 60_000, steps: 1 })?;
        let unsent = |source| HarnessError::Called { tool: slow.name.to_string(), source: Box::new(source) };
        let request = ClientRequest::CallToolRequest(CallToolRequest::new(slow.clone()));
        let handle = two.peer().send_cancellable_request(request, PeerRequestOptions::no_options()).await.map_err(unsent)?;
        let flying = daemon.settled(|held| held.iter().map(|served| served.calls).eq([1])).await?;
        assert_eq!(Vec::from_iter(flying.iter().map(|served| served.calls)), [1], "the slow call is in flight");
        handle.cancel(None).await.map_err(unsent)?;
        let ended = daemon.settled(|held| held.iter().map(|served| served.calls).eq([0])).await?;
        assert_eq!(Vec::from_iter(ended.iter().map(|served| served.calls)), [0], "the cancelled call ends at the server");
        assert_eq!(echoed(&two, "after").await?, "after", "the cancelling session stays usable");
        Ok(())
    })
    .await
}
