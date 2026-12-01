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
async fn program_attached_under_its_own_tmpdir_stops_reads_evaluates_and_runs_on_once_detached(#[case] language: Language) -> Result<(), Failure> {
    scoped(async |scene: &Scene| {
        let fixture = Fixture::of(language);
        let program = scene.prepare(&fixture).await?;
        let mut paced = scene.paced(&fixture, &program).await?;
        let mut agent = scene.connect("agent").await?;
        let mut transcript = Vec::new();
        agent.call(&mut transcript, Call::attach(&fixture, paced.target())).await?;
        paced.step().await?;
        for call in [Call::resume(Action::Wait), Call::read(None), Call::evaluate("value * 10"), Call::detach(false)] {
            agent.call(&mut transcript, call).await?;
        }
        paced.step().await?;
        let written = (paced.line().await?, paced.line().await?);
        assert_eq!(written, ("3".to_owned(), "4".to_owned()), "{language}: the detached program writes the step it stopped in, then takes its next line");
        assert_transcript(scene, &format!("attach-{language}"), &transcript, &paced.numbers());
        paced.closed().await
    })
    .await
}
