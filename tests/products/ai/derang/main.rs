use core::panic::AssertUnwindSafe;
use std::panic;
use std::path::Path;

use derang_tests::{Built, Exchange, HarnessError, Scene};
use futures::FutureExt as _;
use rasm_testing::{Failure, Folder};

// --- [OPERATIONS] ----------------------------------------------------------------------

async fn scoped(test: impl AsyncFnOnce(&Scene) -> Result<(), HarnessError>) -> Result<(), Failure> {
    const BUILT: Built = Built { muxer: env!("CARGO_BIN_FILE_MCP_MUXER"), derang: env!("CARGO_BIN_FILE_DERANG"), rust: env!("CARGO_BIN_EXE_derang-fixture") };
    let ended = async |folder: &Folder| {
        let scene = Scene::new(folder.path(), BUILT)?;
        let outcome = AssertUnwindSafe(test(&scene)).catch_unwind().await;
        scene.ended().await?;
        outcome.unwrap_or_else(|panicked| panic::resume_unwind(panicked))
    };
    Folder::scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), ended).await
}

#[track_caller]
fn assert_transcript(scene: &Scene, name: &str, transcript: &[Exchange], numbers: &[(u32, &str)]) { scene.settings(numbers).bind(|| insta::assert_json_snapshot!(name, transcript)) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod attach;
mod launch;
mod sessions;
