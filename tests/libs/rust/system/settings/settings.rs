use core::assert_matches;
use core::panic::Location;
use std::io;
use std::path::{Path, PathBuf};

use nonempty_collections::NEVec;
use proptest::{prop_assert_eq, property_test};
use rasm_files::Publication;
use rasm_settings::{Document, DocumentError, Documents};
use rasm_testing::scope::{Scope, scoped, scoped_sync};
use rstest::rstest;
use serde::{Deserialize, Serialize};
use serde_path_to_error::Segment;
use toml::Value;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
struct Ports {
    ports: Vec<u16>,
}

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
enum Failure {
    Io(io::Error),
    Parse(toml::de::Error),
    Load(DocumentError),
    #[display("settings refused: {_0:?}")]
    Refused(#[error(not(source))] NEVec<DocumentError>),
    #[display("unexpectedly decoded out-of-range ports: {_0:?}")]
    Accepted(#[error(not(source))] Vec<u16>),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn named(index: usize) -> PathBuf { format!("{index}.toml").into() }

fn layers<'text>(texts: impl IntoIterator<Item = &'text str>) -> Result<Documents, NEVec<DocumentError>> {
    Documents::parse(texts.into_iter().enumerate().map(|(index, text)| Ok(Document { path: named(index), text: text.into() })))
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::empty(&[], "")]
#[case::single(&["name = 'base'"], "name = 'base'")]
#[case::nested(&["[db]\nport = 5432\n[db.tls]\nenabled = true", "[db]\nhost = 'local'", "[db.tls]\ncert = 'server'"], "[db]\nport = 5432\nhost = 'local'\n[db.tls]\nenabled = true\ncert = 'server'")]
#[case::replace_array(&["items = [1, 2, 3]", "items = [4]"], "items = [4]")]
#[case::replace_table(&["[db]\nport = 5432", "db = 'local'"], "db = 'local'")]
#[case::replace_scalar(&["db = 'local'", "[db]\nport = 5432"], "[db]\nport = 5432")]
fn layers_follow_toml_override_contract(#[case] texts: &[&str], #[case] expected: &str) -> Result<(), Failure> {
    assert_eq!(layers(texts.iter().copied())?.decode::<Value>()?, Value::Table(expected.parse::<toml::Table>()?));
    Ok(())
}

#[property_test(config = proptest::test_runner::Config { cases: 32, ..proptest::test_runner::Config::default() })]
fn independent_leaves_survive_while_last_writer_wins(
    #[strategy = proptest::collection::vec(proptest::option::weighted(0.75, proptest::array::uniform(proptest::option::of(-100_i64..100))), 2..5)] changes: Vec<Option<[Option<i64>; 2]>>,
) -> Result<(), proptest::test_runner::TestCaseError> {
    let names = ["port", "retries"];
    let texts = changes
        .iter()
        .map(|&change| {
            let database = match change {
                None => Value::String("reset".into()),
                Some(values) => Value::Table(core::iter::zip(names, values).filter_map(|(key, value)| Some((key.to_owned(), Value::Integer(value?)))).collect()),
            };
            toml::to_string(&toml::Table::from_iter([("db".to_owned(), database)]))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let documents = layers(texts.iter().map(String::as_str)).map_err(Failure::from)?;
    let surviving = changes.iter().enumerate().rev().map_while(|(index, change)| change.map(|values| (index, values)));
    let mut leaves = names.into_iter().enumerate().filter_map(|(field, name)| surviving.clone().find_map(|(layer, values)| values[field].map(|number| (name, layer, number))));
    let database = match changes.last() {
        Some(Some(_)) => Value::Table(leaves.clone().map(|(name, _, number)| (name.to_owned(), Value::Integer(number))).collect()),
        Some(None) | None => Value::String("reset".into()),
    };
    prop_assert_eq!(documents.decode::<Value>()?, Value::Table(core::iter::once(("db".to_owned(), database)).collect()));
    leaves.try_for_each(|(name, index, number)| {
        let origin = documents.origin([Segment::Map { key: "db".into() }, Segment::Map { key: name.into() }]).ok_or(Failure::Missing(Location::caller()))?;
        let number = number.to_string();
        prop_assert_eq!((origin.document.path, origin.span.and_then(|span| origin.document.text.get(span))), (named(index), Some(number.as_str())), "origin of db.{}", name);
        Ok(())
    })
}

#[rstest]
#[case::inherited(&["[db]\nport = 5432", "[db]\nhost = 'local'"], vec![Segment::Map { key: "db".into() }, Segment::Map { key: "port".into() }], 0, "5432")]
#[case::later_leaf(&["[db]\nport = 5432", "[db]\nport = 3306"], vec![Segment::Map { key: "db".into() }, Segment::Map { key: "port".into() }], 1, "3306")]
#[case::replace_ancestor(&["[db]\nport = 5432", "db = 'bad'"], vec![Segment::Map { key: "db".into() }, Segment::Map { key: "port".into() }], 1, "'bad'")]
#[case::replace_array(&["items = [1, 2]", "items = [3]"], vec![Segment::Map { key: "items".into() }, Segment::Seq { index: 1 }], 1, "[3]")]
fn provenance_points_to_effective_source(#[case] texts: &[&str], #[case] segments: Vec<Segment>, #[case] layer: usize, #[case] expected: &str) -> Result<(), Failure> {
    let origin = layers(texts.iter().copied())?.origin(&segments).ok_or(Location::caller())?;
    assert_eq!((origin.document.path, origin.span.and_then(|span| origin.document.text.get(span))), (named(layer), Some(expected)));
    Ok(())
}

#[tokio::test]
async fn reading_and_parsing_failures_accumulate_with_source_paths() -> Result<(), Scope> {
    scoped(Path::new(env!("CARGO_TARGET_TMPDIR")), async |folder| -> Result<(), Failure> {
        let paths = ["absent.toml", "broken.toml"].map(|name| folder.join(name));
        fs_err::tokio::write(&paths[1], "value = [").await?;
        let errors = Documents::read_async(paths.clone()).await.err().ok_or(Location::caller())?;
        let errors = errors.into_iter().collect::<Vec<_>>();
        assert_matches!(&errors[..], [DocumentError::File(source), DocumentError::Parse { origin, .. }] if source.kind() == io::ErrorKind::NotFound && origin.document.path == paths[1]);
        Ok(())
    })
    .await
}

#[test]
fn decode_diagnostic_identifies_bad_array_element() -> Result<(), Failure> {
    let failure = layers(["ports = [80, 443]", "ports = [81, 70000]"])?.decode::<Ports>().map_or_else(Ok, |config| Err(Failure::Accepted(config.ports)))?;
    match &failure {
        error @ DocumentError::Decode { origin: Some(origin), source } => {
            let segments = source.path().iter().collect::<Vec<_>>();
            assert_matches!(segments.as_slice(), [Segment::Map { key }, Segment::Seq { index: 1 }] if key == "ports");
            assert_eq!((&origin.document.path, origin.span.clone().and_then(|span| origin.document.text.get(span))), (&named(1), Some("70000")));
            insta::assert_snapshot!(error.to_string(), @"
            cannot decode settings key `ports[1]`
             --> 1.toml:1:14
              |
            1 | ports = [81, 70000]
              |              ^^^^^
            ");
            Ok(())
        }
        DocumentError::File(_) | DocumentError::Write { .. } | DocumentError::Encode { .. } | DocumentError::Parse { .. } | DocumentError::Decode { .. } => Err(Failure::Load(failure)),
    }
}

#[test]
fn file_creation_and_replacement_preserve_the_selected_policy() -> Result<(), Scope> {
    scoped_sync(Path::new(env!("CARGO_TARGET_TMPDIR")), |folder| -> Result<(), Failure> {
        let path = folder.join("nested/settings.toml");
        let first = Ports { ports: vec![80] };
        let second = Ports { ports: vec![443] };
        assert!(Document::load::<Ports>(&path)?.is_none());
        assert_eq!(Document::load_or_create(&path, || first.clone())?, first);
        assert_matches!(Document::write(&path, Publication::Create, &second), Err(DocumentError::Write { source, .. }) if source.kind() == io::ErrorKind::AlreadyExists);
        assert_eq!(Document::load_or_create(&path, || second.clone())?, first);
        Document::write(&path, Publication::Replace, &second)?;
        assert_eq!(Documents::read([path])?.decode::<Ports>()?, second);
        Ok(())
    })
}
