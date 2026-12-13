use std::path::Path;
use std::process::Stdio;

use rasm_testing::{Scope, isolated, scoped};
use rmcp::transport::StreamableHttpServerConfig;
use rmcp::transport::streamable_http_server::session::local::LocalSessionManager;
use rstest::rstest;
use tokio::net::TcpListener;
use tokio_util::sync::CancellationToken;

use crate::Failure;
use crate::everything::everything;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::revision_2025_11_25("2025-11-25")]
#[case::revision_2026_07_28("2026-07-28")]
#[tokio::test]
async fn server_passes_conformance_except_listed_checks(#[case] revision: &str) -> Result<(), Scope> {
    scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Path| -> Result<(), Failure> {
        let (hub, _app) = everything().await?;
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let address = listener.local_addr()?;
        let service = hub.http(address, LocalSessionManager::default().into(), StreamableHttpServerConfig::default());
        let shutdown = CancellationToken::new();
        let server = axum::serve(listener, axum::Router::new().nest_service("/mcp", service)).with_graceful_shutdown(shutdown.clone().cancelled_owned());
        let run = async {
            let _shutdown = shutdown.drop_guard();
            isolated("conformance", folder)
                .args(["server", "--url", &format!("http://{address}/mcp"), "--requirements", revision, "--expected-failures"])
                .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("expected-failures.json"))
                .arg("--output-dir")
                .arg(folder)
                .stdin(Stdio::null())
                .output()
                .await
        };
        let (served, ran) = tokio::join!(server.into_future(), run);
        served?;
        let output = ran?;
        assert!(output.status.success(), "{revision}:\n{}{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
        Ok(())
    })
    .await
}
