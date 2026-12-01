use derang_tests::{Call, Fixture, HarnessError, Language, Scene};
use rasm_testing::Failure;
use uuid::Uuid;

use crate::{assert_transcript, scoped};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread")]
async fn session_of_one_connection_is_absent_from_another_and_an_unknown_handle_names_none() -> Result<(), Failure> {
    scoped(async |scene: &Scene| {
        let fixture = Fixture::of(Language::Rust);
        let program = scene.prepare(&fixture).await?;
        let (mut first, mut second) = (scene.connect("first").await?, scene.connect("second").await?);
        let mut transcript = Vec::new();
        first.call(&mut transcript, Call::launch(&fixture, &program, scene.folder())).await?;
        let handle = first.handle().ok_or(HarnessError::Unhanded { connection: "first" })?.to_owned();
        for call in [Call::list(), Call::read(Some(1)), Call::read(None).handed(handle), Call::read(None).handed(Uuid::nil().to_string())] {
            second.call(&mut transcript, call).await?;
        }
        first.call(&mut transcript, Call::detach(true)).await?;
        assert_transcript(scene, "sessions", &transcript, &[]);
        Ok(())
    })
    .await
}
