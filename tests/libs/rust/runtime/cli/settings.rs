use std::io;
use std::sync::LazyLock;

use camino::Utf8PathBuf;
use nonempty_collections::NEVec;
use proptest::{prop_assert_eq, property_test};
use rasm_cli::{CommandError, Phase, decoded};
use rstest::rstest;
use serde_path_to_error::Segment;
use tempfile::TempDir;
use tokio::runtime::{Builder, Runtime};
use toml::Value;

// --- [CONSTANTS] -----------------------------------------------------------------------

static RUNTIME: LazyLock<io::Result<Runtime>> = LazyLock::new(|| Builder::new_current_thread().enable_all().build());

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, serde::Deserialize)]
struct Config {
    ports: Vec<u16>,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Toml(#[from] toml::de::Error),
    #[error("settings refused: {0:?}")]
    Refused(NEVec<CommandError>),
    #[error("fixture path is not UTF-8")]
    Path,
    #[error("expected a settings origin")]
    Origin,
    #[error("unexpectedly decoded out-of-range ports: {0:?}")]
    Accepted(Vec<u16>),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn layers(folder: &TempDir, texts: &[&str]) -> Result<Vec<Utf8PathBuf>, Failure> {
    texts
        .iter()
        .enumerate()
        .map(|(index, text)| {
            let path = Utf8PathBuf::from_path_buf(folder.path().join(format!("{index}.toml"))).map_err(|_| Failure::Path)?;
            fs_err::write(&path, text)?;
            Ok(path)
        })
        .collect()
}

#[rstest]
#[case::empty(&[], "")]
#[case::single(&["name = 'base'"], "name = 'base'")]
#[case::nested(&["[db]\nport = 5432\n[db.tls]\nenabled = true", "[db]\nhost = 'local'", "[db.tls]\ncert = 'server'"], "[db]\nport = 5432\nhost = 'local'\n[db.tls]\nenabled = true\ncert = 'server'")]
#[case::replace_array(&["items = [1, 2, 3]", "items = [4]"], "items = [4]")]
#[case::replace_table(&["[db]\nport = 5432", "db = 'local'"], "db = 'local'")]
#[case::replace_scalar(&["db = 'local'", "[db]\nport = 5432"], "[db]\nport = 5432")]
#[tokio::test]
async fn layers_follow_toml_override_contract(#[case] texts: &[&str], #[case] expected: &str) -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let (actual, _) = decoded::<Value>(layers(&folder, texts)?).await.map_err(Failure::Refused)?;
    assert_eq!(actual, Value::Table(expected.parse::<toml::Table>()?));
    Ok(())
}

#[rstest]
#[case::inherited(&["[db]\nport = 5432", "[db]\nhost = 'local'"], vec![Segment::Map { key: "db".into() }, Segment::Map { key: "port".into() }], 0, "5432")]
#[case::later_leaf(&["[db]\nport = 5432", "[db]\nport = 3306"], vec![Segment::Map { key: "db".into() }, Segment::Map { key: "port".into() }], 1, "3306")]
#[case::replace_ancestor(&["[db]\nport = 5432", "db = 'bad'"], vec![Segment::Map { key: "db".into() }, Segment::Map { key: "port".into() }], 1, "'bad'")]
#[case::replace_array(&["items = [1, 2]", "items = [3]"], vec![Segment::Map { key: "items".into() }, Segment::Seq { index: 1 }], 1, "[3]")]
#[tokio::test]
async fn provenance_points_to_effective_source(#[case] texts: &[&str], #[case] segments: Vec<Segment>, #[case] layer: usize, #[case] expected: &str) -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let paths = layers(&folder, texts)?;
    let (_, provenance) = decoded::<Value>(paths.clone()).await.map_err(Failure::Refused)?;
    let origin = provenance.origin(&segments).ok_or(Failure::Origin)?;
    assert_eq!(origin.path, paths[layer]);
    assert_eq!(origin.span.and_then(|span| origin.text.get(span)), Some(expected));
    Ok(())
}

#[tokio::test]
async fn reading_and_parsing_failures_accumulate_with_source_paths() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let paths = layers(&folder, &["broken = [", "value = {"])?;
    let missing = Utf8PathBuf::from_path_buf(folder.path().join("absent.toml")).map_err(|_| Failure::Path)?;
    let outcome = decoded::<Value>([missing, paths[0].clone(), paths[1].clone()]).await;
    let Err(errors) = outcome else {
        return Err(Failure::Origin);
    };
    let absent = errors.iter().filter(|error| matches!(error, CommandError::File(source) if source.kind() == io::ErrorKind::NotFound)).count();
    let parsed = errors
        .iter()
        .filter_map(|error| match error {
            CommandError::Settings { phase: Phase::Parse(origin), .. } => Some(origin.path.clone()),
            CommandError::Io { .. } | CommandError::File(_) | CommandError::Folder { .. } | CommandError::Settings { phase: Phase::Decode { .. }, .. } => None,
        })
        .collect::<std::collections::BTreeSet<_>>();
    assert_eq!((absent, parsed), (1, paths.into_iter().collect()));
    assert_eq!(sysexits::ExitCode::from(errors.into_iter().find(|error| matches!(error, CommandError::Settings { .. })).ok_or(Failure::Origin)?), sysexits::ExitCode::Config);
    Ok(())
}

#[tokio::test]
async fn decode_diagnostic_identifies_bad_array_element() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let paths = layers(&folder, &["ports = [80, 443]", "ports = [81, 70000]"])?;
    match decoded::<Config>(paths.clone()).await {
        Err(errors) => {
            let CommandError::Settings { phase: Phase::Decode { origin: Some(origin), path }, .. } = errors.first() else {
                return Err(Failure::Refused(errors));
            };
            assert_eq!(path.to_string(), "ports[1]");
            assert_eq!((&origin.path, origin.span.clone().and_then(|span| origin.text.get(span))), (&paths[1], Some("70000")));
            insta::assert_snapshot!(errors.first().to_string().replace(paths[1].as_str(), "settings.toml"), @"
            cannot decode settings key `ports[1]`
             --> settings.toml:1:14
              |
            1 | ports = [81, 70000]
              |              ^^^^^
            ");
        }
        Ok((config, _)) => return Err(Failure::Accepted(config.ports)),
    }
    Ok(())
}

#[property_test(config = proptest::test_runner::Config { cases: 32, ..proptest::test_runner::Config::default() })]
fn independent_leaves_survive_while_last_writer_wins(
    #[strategy = proptest::collection::vec((proptest::bool::weighted(0.25), proptest::option::of(-100_i64..100), proptest::option::of(-100_i64..100)), 2..5)] changes: Vec<(
        bool,
        Option<i64>,
        Option<i64>,
    )>,
) -> Result<(), proptest::test_runner::TestCaseError> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let displayed = changes
        .iter()
        .map(|(reset, port, retries)| match reset {
            true => "db = 'reset'".to_owned(),
            false => {
                let rows = [("port", port), ("retries", retries)].into_iter().filter_map(|(key, value)| value.map(|number| format!("{key} = {number}\n"))).collect::<String>();
                format!("[db]\n{rows}")
            }
        })
        .collect::<Vec<_>>();
    let paths = layers(&folder, &displayed.iter().map(String::as_str).collect::<Vec<_>>())?;
    let runtime = RUNTIME.as_ref().map_err(|error| proptest::test_runner::TestCaseError::fail(error.to_string()))?;
    let (actual, provenance) = runtime.block_on(decoded::<Value>(paths.clone())).map_err(Failure::Refused)?;
    let surviving = changes.iter().enumerate().rev().take_while(|(_, (reset, ..))| !reset).collect::<Vec<_>>();
    let leaves = [
        ("port", surviving.iter().find_map(|(index, (_, port, _))| port.map(|number| (*index, number)))),
        ("retries", surviving.iter().find_map(|(index, (_, _, retries))| retries.map(|number| (*index, number)))),
    ]
    .into_iter()
    .filter_map(|(name, leaf)| leaf.map(|(index, number)| (name, index, number)))
    .collect::<Vec<_>>();
    let database = match surviving.as_slice() {
        [] => Value::String("reset".into()),
        _ => Value::Table(leaves.iter().map(|&(name, _, number)| (name.to_owned(), Value::Integer(number))).collect()),
    };
    prop_assert_eq!(actual, Value::Table(core::iter::once(("db".to_owned(), database)).collect()));
    let origins = leaves
        .iter()
        .map(|&(name, _, _)| {
            let origin = provenance.origin([Segment::Map { key: "db".into() }, Segment::Map { key: name.into() }]).ok_or(Failure::Origin)?;
            Ok((origin.path, origin.span.and_then(|span| origin.text.get(span)).map(str::to_owned)))
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    prop_assert_eq!(origins, leaves.iter().map(|&(_, index, number)| (paths[index].clone(), Some(number.to_string()))).collect::<Vec<_>>());
    Ok(())
}
