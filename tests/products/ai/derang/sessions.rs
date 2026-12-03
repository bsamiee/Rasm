use derang_tests::{Call, Fixture, Language, Lifecycle, Scene};
use rasm_testing::Failure;
use uuid::Uuid;

use crate::{assert_transcript, scoped};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread")]
async fn session_of_one_process_is_unknown_to_another_restarts_with_its_id_and_breakpoints_and_refuses_once_detached() -> Result<(), Failure> {
    scoped(async |scene: &Scene| {
        let fixture = Fixture::of(Language::Rust);
        let program = scene.prepare(&fixture).await?;
        let (mut first, mut second) = (scene.connect("first").await?, scene.connect("second").await?);
        let mut transcript = Vec::new();
        first.call(&mut transcript, Call::launch(&fixture, &program, scene.folder(), Vec::new())).await?;
        let launched = first.session()?.to_owned();
        for call in [Call::session(Lifecycle::List), Call::read().named(launched.clone()), Call::read().named(Uuid::nil().to_string())] {
            second.call(&mut transcript, call).await?;
        }
        for call in [Call::frames(2), Call::session(Lifecycle::Restart), Call::detach(true), Call::read(), Call::launch(&fixture, &program, scene.folder(), vec!["--help"]), Call::detach(true)] {
            first.call(&mut transcript, call).await?;
        }
        assert_transcript(scene, "sessions", &transcript, &[]);
        Ok(())
    })
    .await
}
