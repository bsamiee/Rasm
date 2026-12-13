use std::path::Path;
use std::process::Stdio;

use rasm_testing::{Scope, scoped};
use rmcp::transport::StreamableHttpServerConfig;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rstest::rstest;
use tokio::net::TcpListener;
use tokio::process::Command;
use tokio_util::task::AbortOnDropHandle;

use crate::Failure;
use crate::everything::everything;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::revision_2025_11_25("2025-11-25")]
#[case::revision_2026_07_28("2026-07-28")]
#[tokio::test(flavor = "multi_thread")]
async fn server_meets_every_requirement(#[case] revision: &str) -> Result<(), Scope> {
    scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Path| -> Result<(), Failure> {
        let (hub, _app) = everything().await?;
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let address = listener.local_addr()?;
        let service = hub.http(address, LocalSessionManager::default().into(), StreamableHttpServerConfig::default());
        let _serving = AbortOnDropHandle::new(tokio::spawn(axum::serve(listener, axum::Router::new().nest_service("/mcp", service)).into_future()));
        let mut runner = Command::new("conformance");
        runner.args(["server", "--url", &format!("http://{address}/mcp"), "--requirements", revision, "--expected-failures"]);
        runner.arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("expected-failures.yaml")).arg("--output-dir").arg(folder);
        let output = runner.stdin(Stdio::null()).kill_on_drop(true).output().await?;
        assert!(output.status.success(), "{revision}:\n{}{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
        Ok(())
    })
    .await
}
