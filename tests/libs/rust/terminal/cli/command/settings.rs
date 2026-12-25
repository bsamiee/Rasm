use core::assert_matches;
use core::panic::Location;
use std::io;

use camino::Utf8PathBuf;
use proptest::{prop_assert_eq, property_test};
use rasm_cli::settings::{Documents, LoadError};
use rstest::rstest;
use serde_path_to_error::Segment;
use tempfile::TempDir;
use tokio::runtime::Builder;
use toml::Value;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Debug, serde::Deserialize)]
struct Config {
    ports: Vec<u16>,
}

fn layers(texts: impl IntoIterator<Item: AsRef<[u8]>>) -> Result<(TempDir, Vec<Utf8PathBuf>), Failure> {
    let directory = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let folder = Utf8PathBuf::try_from(directory.path().to_owned()).map_err(io::Error::other)?;
    let paths = texts
        .into_iter()
        .enumerate()
        .map(|(index, text)| {
            let path = folder.join(format!("{index}.toml"));
            fs_err::write(&path, text)?;
            Ok(path)
        })
        .collect::<Result<_, io::Error>>()?;
    Ok((directory, paths))
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::empty(&[], "")]
#[case::single(&["name = 'base'"], "name = 'base'")]
#[case::nested(&["[db]\nport = 5432\n[db.tls]\nenabled = true", "[db]\nhost = 'local'", "[db.tls]\ncert = 'server'"], "[db]\nport = 5432\nhost = 'local'\n[db.tls]\nenabled = true\ncert = 'server'")]
#[case::replace_array(&["items = [1, 2, 3]", "items = [4]"], "items = [4]")]
#[case::replace_table(&["[db]\nport = 5432", "db = 'local'"], "db = 'local'")]
#[case::replace_scalar(&["db = 'local'", "[db]\nport = 5432"], "[db]\nport = 5432")]
#[tokio::test]
async fn layers_follow_toml_override_contract(#[case] texts: &[&str], #[case] expected: &str) -> Result<(), Failure> {
    let (_directory, paths) = layers(texts)?;
    let actual = Documents::read(paths).await?.decode::<Value>()?;
    assert_eq!(actual, Value::Table(expected.parse::<toml::Table>()?));
    Ok(())
}

#[property_test(config = proptest::test_runner::Config { cases: 32, ..proptest::test_runner::Config::default() })]
fn independent_leaves_survive_while_last_writer_wins(
    #[strategy = proptest::collection::vec(proptest::option::weighted(0.75, proptest::array::uniform(proptest::option::of(-100_i64..100))), 2..5)] changes: Vec<Option<[Option<i64>; 2]>>,
) -> Result<(), proptest::test_runner::TestCaseError> {
    let names = ["port", "retries"];
    let layers_text = changes
        .iter()
        .map(|&change| {
            let database = match change {
                None => Value::String("reset".into()),
                Some(values) => Value::Table(core::iter::zip(names, values).filter_map(|(key, value)| Some((key.to_owned(), Value::Integer(value?)))).collect()),
            };
            toml::to_string(&toml::Table::from_iter([("db".to_owned(), database)]))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let (_directory, paths) = layers(layers_text)?;
    let runtime = Builder::new_current_thread().enable_all().build()?;
    let documents = runtime.block_on(Documents::read(paths.iter().cloned())).map_err(Failure::from)?;
    let actual = documents.decode::<Value>()?;
    let surviving = changes.iter().enumerate().rev().map_while(|(index, change)| change.map(|values| (index, values)));
    let mut leaves = names.into_iter().enumerate().filter_map(|(field, name)| surviving.clone().find_map(|(layer, values)| values[field].map(|number| (name, layer, number))));
    let database = match changes.last() {
        Some(Some(_)) => Value::Table(leaves.clone().map(|(name, _, number)| (name.to_owned(), Value::Integer(number))).collect()),
        Some(None) | None => Value::String("reset".into()),
    };
    prop_assert_eq!(actual, Value::Table(core::iter::once(("db".to_owned(), database)).collect()));
    leaves.try_for_each(|(name, index, number)| {
        let origin = documents.origin([Segment::Map { key: "db".into() }, Segment::Map { key: name.into() }]).ok_or(Failure::Missing(Location::caller()))?;
        let number = number.to_string();
        prop_assert_eq!((&origin.document.path, origin.span.and_then(|span| origin.document.text.get(span))), (&paths[index], Some(number.as_str())), "origin of db.{}", name);
        Ok(())
    })
}

#[rstest]
#[case::inherited(&["[db]\nport = 5432", "[db]\nhost = 'local'"], vec![Segment::Map { key: "db".into() }, Segment::Map { key: "port".into() }], 0, "5432")]
#[case::later_leaf(&["[db]\nport = 5432", "[db]\nport = 3306"], vec![Segment::Map { key: "db".into() }, Segment::Map { key: "port".into() }], 1, "3306")]
#[case::replace_ancestor(&["[db]\nport = 5432", "db = 'bad'"], vec![Segment::Map { key: "db".into() }, Segment::Map { key: "port".into() }], 1, "'bad'")]
#[case::replace_array(&["items = [1, 2]", "items = [3]"], vec![Segment::Map { key: "items".into() }, Segment::Seq { index: 1 }], 1, "[3]")]
#[tokio::test]
async fn provenance_points_to_effective_source(#[case] texts: &[&str], #[case] segments: Vec<Segment>, #[case] layer: usize, #[case] expected: &str) -> Result<(), Failure> {
    let (_directory, paths) = layers(texts)?;
    let documents = Documents::read(paths.iter().cloned()).await?;
    let origin = documents.origin(&segments).ok_or(Location::caller())?;
    assert_eq!(origin.document.path, paths[layer]);
    assert_eq!(origin.span.and_then(|span| origin.document.text.get(span)), Some(expected));
    Ok(())
}

#[tokio::test]
async fn reading_and_parsing_failures_accumulate_with_source_paths() -> Result<(), Failure> {
    let (folder, paths) = layers(["broken = [", "value = {"])?;
    let missing = Utf8PathBuf::try_from(folder.path().join("absent.toml")).map_err(io::Error::other)?;
    let outcome = Documents::read(core::iter::once(missing).chain(paths.iter().cloned())).await;
    let errors = outcome.err().ok_or(Location::caller())?;
    let absent = errors.iter().filter(|error| matches!(error, LoadError::File(source) if source.kind() == io::ErrorKind::NotFound)).count();
    let parsed = errors
        .iter()
        .filter_map(|error| match error {
            LoadError::Parse { origin, .. } => Some(origin.document.path.as_path()),
            LoadError::File(_) | LoadError::Decode { .. } => None,
        })
        .collect::<std::collections::BTreeSet<_>>();
    assert_eq!((absent, parsed), (1, paths.iter().map(Utf8PathBuf::as_path).collect()));
    assert_eq!(sysexits::ExitCode::from(errors.into_iter().find(|error| matches!(error, LoadError::Parse { .. })).ok_or(Location::caller())?), sysexits::ExitCode::Config);
    Ok(())
}

#[tokio::test]
async fn decode_diagnostic_identifies_bad_array_element() -> Result<(), Failure> {
    let (_directory, paths) = layers(["ports = [80, 443]", "ports = [81, 70000]"])?;
    let failure = Documents::read(paths.iter().cloned()).await?.decode::<Config>().map_or_else(Ok, |config| Err(Failure::Accepted(config.ports)))?;
    match &failure {
        error @ LoadError::Decode { origin: Some(origin), source } => {
            let segments = source.path().iter().collect::<Vec<_>>();
            assert_matches!(segments.as_slice(), [Segment::Map { key }, Segment::Seq { index: 1 }] if key == "ports");
            assert_eq!((&origin.document.path, origin.span.clone().and_then(|span| origin.document.text.get(span))), (&paths[1], Some("70000")));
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
