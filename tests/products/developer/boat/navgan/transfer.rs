use rstest::rstest;
use serde::Deserialize;
use wiremock::{Request, ResponseTemplate};

use crate::support::boat::{ID, SECRET};
use crate::support::setup::Setup;
use crate::support::{Failure, write};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct Fetch {
    route: String,
    download_fallback: Option<String>,
    files: u64,
    bytes: usize,
}

#[derive(Debug, PartialEq, Eq, Deserialize)]
struct Member {
    id: String,
    this_workspace: bool,
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::signed_download(None, "signed_url")]
#[case::refused_download(Some(403), "ssh")]
fn fetch_preserves_bytes_and_keeps_signed_download_requests_separate_from_api_auth(#[case] refusal: Option<u16>, #[case] route: &str) -> Result<(), Failure> {
    let setup = Setup::started("")?;
    let signed_download = |request: &Request| request.method.as_str() == "GET" && request.url.path().starts_with("/download/");
    setup.boat.rule(move |request| refusal.filter(|_| signed_download(request)).map(ResponseTemplate::new));

    let source = "ignored/artifact";
    let data = b"archive\x00\xff\n";
    let destination = setup.scratch.path("artifact");
    write(&setup.sandbox().join(source), data)?;
    let ran = setup.run_with(&["--json", "fetch", "--member", ID, source, &destination.to_string_lossy()], |call| call.env("BOATPARTY_SIGNED_URL_MIN_BYTES", "1"))?.succeeded();
    let fetched = ran.decode::<Fetch>()?;
    assert_eq!((fetched.route.as_str(), fetched.files, fetched.bytes, fs_err::read(&destination)?), (route, 1, data.len(), data.to_vec()));
    assert_eq!(fetched.download_fallback.is_some(), refusal.is_some());
    assert_eq!((ran.stdout().find(SECRET), ran.stderr().find(SECRET)), (None, None), "the signed URL was printed");
    assert_eq!(setup.members::<Member>()?, [Member { id: ID.to_owned(), this_workspace: true }]);

    let world = setup.boat.world();
    let headers = world.requests.iter().filter(|request| signed_download(request)).map(|request| request.headers.get("authorization")).collect::<Vec<_>>();
    assert_eq!(headers, [None], "exactly one signed request without API authentication");
    Ok(())
}
