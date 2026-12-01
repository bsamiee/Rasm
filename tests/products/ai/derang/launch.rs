use derang_tests::{Action, Call, Fixture, Language, Scene};
use rasm_testing::Failure;
use rstest::rstest;

use crate::{assert_transcript, scoped};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::javascript(Language::Javascript)]
#[case::python(Language::Python)]
#[case::dotnet(Language::Dotnet)]
#[case::cpp(Language::Cpp)]
#[case::rust(Language::Rust)]
#[case::swift(Language::Swift)]
#[tokio::test(flavor = "multi_thread")]
async fn launched_program_stops_at_a_statement_reads_evaluates_continues_and_ends(#[case] language: Language) -> Result<(), Failure> {
    scoped(async |scene: &Scene| {
        let fixture = Fixture::of(language);
        let program = scene.prepare(&fixture).await?;
        let mut agent = scene.connect("agent").await?;
        let mut transcript = Vec::new();
        for call in [Call::launch(&fixture, &program, scene.folder(), Vec::new()), Call::read(None), Call::evaluate("value * 10"), Call::resume(Action::Continue), Call::detach(true)] {
            agent.call(&mut transcript, call).await?;
        }
        assert_transcript(scene, &format!("launch-{language}"), &transcript, &[]);
        Ok(())
    })
    .await
}
