use core::panic::Location;
use std::io;

use camino::{Utf8Path, Utf8PathBuf};
use proptest::{prop_assert_eq, property_test};
use rasm_cli::settings::{Documents, LoadError};
use rstest::rstest;
use serde_path_to_error::Segment;
use tempfile::TempDir;
use tokio::runtime::Builder;
use toml::Value;

use crate::errors::Failure;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, serde::Deserialize)]
struct Config {
    ports: Vec<u16>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn layers(folder: &TempDir, texts: impl IntoIterator<Item: AsRef<[u8]>>) -> Result<Vec<Utf8PathBuf>, Failure> {
    let folder = Utf8Path::from_path(folder.path()).ok_or(Location::caller())?;
    texts
        .into_iter()
        .enumerate()
        .map(|(index, text)| {
            let path = folder.join(format!("{index}.toml"));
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
    let actual = Documents::read(layers(&folder, texts)?).await?.decode::<Value>()?;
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
    let documents = Documents::read(paths.iter().cloned()).await?;
    let origin = documents.origin(&segments).ok_or(Location::caller())?;
    assert_eq!(origin.path, paths[layer]);
    assert_eq!(origin.span.and_then(|span| origin.text.get(span)), Some(expected));
    Ok(())
}

#[tokio::test]
async fn reading_and_parsing_failures_accumulate_with_source_paths() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let paths = layers(&folder, ["broken = [", "value = {"])?;
    let missing = Utf8PathBuf::try_from(folder.path().join("absent.toml")).map_err(io::Error::other)?;
    let outcome = Documents::read(core::iter::once(missing).chain(paths.iter().cloned())).await;
    let errors = outcome.err().ok_or(Location::caller())?;
    let absent = errors.iter().filter(|error| matches!(error, LoadError::File(source) if source.kind() == io::ErrorKind::NotFound)).count();
    let parsed = errors
        .iter()
        .filter_map(|error| match error {
            LoadError::Parse { origin, .. } => Some(origin.path.as_path()),
            LoadError::File(_) | LoadError::Decode { .. } => None,
        })
        .collect::<std::collections::BTreeSet<_>>();
    assert_eq!((absent, parsed), (1, paths.iter().map(Utf8PathBuf::as_path).collect()));
    assert_eq!(sysexits::ExitCode::from(errors.into_iter().find(|error| matches!(error, LoadError::Parse { .. })).ok_or(Location::caller())?), sysexits::ExitCode::Config);
    Ok(())
}

#[tokio::test]
async fn decode_diagnostic_identifies_bad_array_element() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let paths = layers(&folder, ["ports = [80, 443]", "ports = [81, 70000]"])?;
    let failure = Documents::read(paths.iter().cloned()).await?.decode::<Config>().map_or_else(Ok, |config| Err(Failure::Accepted(config.ports)))?;
    match &failure {
        error @ LoadError::Decode { origin: Some(origin), source } => {
            assert_eq!(source.path().to_string(), "ports[1]");
            assert_eq!((&origin.path, origin.span.clone().and_then(|span| origin.text.get(span))), (&paths[1], Some("70000")));
            insta::assert_snapshot!(error.to_string().replace(paths[1].as_str(), "settings.toml"), @"
            cannot decode settings key `ports[1]`
             --> settings.toml:1:14
              |
            1 | ports = [81, 70000]
              |              ^^^^^
            ");
            Ok(())
        }
        LoadError::File(_) | LoadError::Parse { .. } | LoadError::Decode { .. } => Err(Failure::Decode(failure)),
    }
}

#[property_test(config = proptest::test_runner::Config { cases: 32, ..proptest::test_runner::Config::default() })]
fn independent_leaves_survive_while_last_writer_wins(
    #[strategy = proptest::collection::vec(proptest::option::weighted(0.75, (proptest::option::of(-100_i64..100), proptest::option::of(-100_i64..100))), 2..5)] changes: Vec<
        Option<(Option<i64>, Option<i64>)>,
    >,
) -> Result<(), proptest::test_runner::TestCaseError> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let paths = layers(
        &folder,
        changes.iter().map(|change| {
            change.map_or_else(
                || "db = 'reset'".to_owned(),
                |(port, retries)| {
                    format!("[db]\n{}", [("port", port), ("retries", retries)].into_iter().filter_map(|(key, value)| value.map(|number| format!("{key} = {number}\n"))).collect::<String>())
                },
            )
        }),
    )?;
    let runtime = Builder::new_current_thread().enable_all().build()?;
    let documents = runtime.block_on(Documents::read(paths.iter().cloned())).map_err(Failure::from)?;
    let actual = documents.decode::<Value>()?;
    let surviving = || changes.iter().enumerate().rev().map_while(|(index, change)| change.map(|leaves| (index, leaves)));
    let mut leaves =
        [("port", surviving().find_map(|(index, (port, _))| port.map(|number| (index, number)))), ("retries", surviving().find_map(|(index, (_, retries))| retries.map(|number| (index, number))))]
            .into_iter()
            .filter_map(|(name, leaf)| leaf.map(|(index, number)| (name, index, number)));
    let database = match changes.last() {
        Some(Some(_)) => Value::Table(leaves.clone().map(|(name, _, number)| (name.to_owned(), Value::Integer(number))).collect()),
        Some(None) | None => Value::String("reset".into()),
    };
    prop_assert_eq!(actual, Value::Table(core::iter::once(("db".to_owned(), database)).collect()));
    leaves.try_for_each(|(name, index, number)| {
        let origin = documents.origin([Segment::Map { key: "db".into() }, Segment::Map { key: name.into() }]).ok_or(Failure::Missing(Location::caller()))?;
        let number = number.to_string();
        prop_assert_eq!((&origin.path, origin.span.and_then(|span| origin.text.get(span))), (&paths[index], Some(number.as_str())), "origin of db.{}", name);
        Ok(())
    })
}
