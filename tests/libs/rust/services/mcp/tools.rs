use core::time::Duration;

use claims::{assert_err, assert_ok};
use rasm_mcp_tests::{Everything, Recorder, Seen, everything, paired};
use rmcp::model::ProtocolVersion;
use rmcp::service::ClientLifecycleMode;
use tokio::time;

use crate::seen;

// --- [LIST_CHANGED]

#[tokio::test]
async fn disable_enable_sends_tool_list_changed() {
    let (shared, app) = assert_ok!(everything().await);
    let (recorder, mut events) = Recorder::new(ProtocolVersion::V_2025_11_25);
    let (running, _serving) = assert_ok!(paired(shared.connection(), recorder, ClientLifecycleMode::Initialize).await);
    let listed = async || Vec::from_iter(assert_ok!(running.peer().list_tools(None).await).tools.into_iter().map(|tool| tool.name.into_owned()));
    let all = listed().await;
    assert!(all.iter().any(|name| name == "greet"));
    app.routers.disable("greet");
    assert!(matches!(seen(&mut events).await, Seen::ToolsChanged), "disabling a tool notifies the client");
    assert_eq!(listed().await, Vec::from_iter(all.iter().filter(|name| *name != "greet").cloned()), "a disabled tool leaves the list");
    app.routers.enable("greet");
    assert!(matches!(seen(&mut events).await, Seen::ToolsChanged), "enabling a tool notifies the client");
    assert_eq!(listed().await, all, "an enabled tool returns to the list");
}

#[tokio::test(start_paused = true)]
async fn storing_an_identical_tool_router_sends_no_tool_list_changed() {
    let (shared, app) = assert_ok!(everything().await);
    let (recorder, mut events) = Recorder::new(ProtocolVersion::V_2025_11_25);
    let (running, _serving) = assert_ok!(paired(shared.connection(), recorder, ClientLifecycleMode::Initialize).await);
    let before = assert_ok!(running.peer().list_tools(None).await).tools;
    assert_ok!(app.routers.tools(Everything::tool_router()));
    assert_eq!(assert_ok!(running.peer().list_tools(None).await).tools, before, "an identical tool router lists the same tools");
    app.routers.disable("greet");
    assert!(matches!(seen(&mut events).await, Seen::ToolsChanged), "the disable after the store is told");
    assert_err!(time::timeout(Duration::from_secs(1), events.recv()).await, "an identical tool router changes no listing, so the disable is told alone once every task is idle");
}
