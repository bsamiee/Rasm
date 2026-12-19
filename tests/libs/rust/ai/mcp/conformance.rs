use std::path::Path;
use std::process::Stdio;

use rasm_testing::{Scope, isolated, scoped};
use rmcp::transport::StreamableHttpServerConfig;
use rstest::rstest;

use crate::Failure;
use crate::everything::everything;
use crate::http::endpoint;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::revision_2025_11_25("2025-11-25")]
#[case::revision_2026_07_28("2026-07-28")]
#[tokio::test]
async fn server_passes_conformance_except_listed_checks(#[case] revision: &str) -> Result<(), Scope> {
    scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder: &Path| -> Result<(), Failure> {
        let (hub, _app) = everything().await?;
        let output = endpoint(&hub, StreamableHttpServerConfig::default(), async |address| {
            Ok(isolated("conformance", folder)
                .args(["server", "--url", &format!("http://{address}/mcp"), "--requirements", revision, "--expected-failures"])
                .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("expected-failures.json"))
                .arg("--output-dir")
                .arg(folder)
                .stdin(Stdio::null())
                .output()
                .await?)
        })
        .await?;
        assert!(output.status.success(), "{revision}:\n{}{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
        Ok(())
    })
    .await
}
