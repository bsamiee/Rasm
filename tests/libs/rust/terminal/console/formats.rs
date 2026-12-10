use core::str;

use rstest::rstest;
use serde_json::{Value, json};

use crate::{Failure, decoded, output};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::batch_edge("256", 256)]
#[case::multiple_batches("257", 257)]
#[tokio::test]
async fn json_is_one_complete_array(#[case] count: &str, #[case] length: usize) -> Result<(), Failure> {
    let got = output(&["--format", "json", "rows", "--count", count]).await?;
    let expected = (0..length).map(|id| json!({"id": id, "label": "oak"})).collect::<Vec<_>>();
    assert_eq!((got.status.code(), decoded::<Vec<Value>>(&got.stdout)?), (Some(0), expected));
    Ok(())
}

#[tokio::test]
async fn default_json_lines_keep_every_record_across_batch_boundary() -> Result<(), Failure> {
    let got = output(&["rows", "--count", "257"]).await?;
    let rows = str::from_utf8(&got.stdout)?.lines().map(|line| decoded::<Value>(line.as_bytes())).collect::<Result<Vec<_>, _>>()?;
    let expected = (0..257).map(|id| json!({"id": id, "label": "oak"})).collect::<Vec<_>>();
    assert_eq!((got.status.code(), rows), (Some(0), expected));
    Ok(())
}

#[tokio::test]
async fn csv_writes_one_header_and_all_rows_across_batches() -> Result<(), Failure> {
    let got = output(&["--format", "csv", "rows", "--count", "257"]).await?;
    let mut reader = csv::ReaderBuilder::new().has_headers(false).from_reader(got.stdout.as_slice());
    let rows = reader.records().collect::<Result<Vec<_>, _>>()?;
    let expected = core::iter::once(csv::StringRecord::from(vec!["id", "label"])).chain((0..257).map(|id| csv::StringRecord::from(vec![id.to_string(), "oak".to_owned()]))).collect::<Vec<_>>();
    assert_eq!((got.status.code(), rows), (Some(0), expected));
    Ok(())
}

#[rstest]
#[case::stream_item("item-failure")]
#[case::partial_serialization("partial")]
#[tokio::test]
async fn json_rejects_only_bad_item_without_corrupting_array(#[case] scenario: &str) -> Result<(), Failure> {
    let got = output(&["--format", "json", scenario]).await?;
    assert_eq!(got.status.code(), Some(65));
    assert_eq!(decoded::<Value>(&got.stdout)?, json!([{"id": 1, "label": "before"}, {"id": 3, "label": "after"}]));
    Ok(())
}

#[rstest]
#[case::stream_item("item-failure")]
#[case::partial_serialization("partial")]
#[tokio::test]
async fn jsonl_rejects_only_bad_item_without_emitting_partial_line(#[case] scenario: &str) -> Result<(), Failure> {
    let got = output(&["--format", "jsonl", scenario]).await?;
    assert_eq!(got.status.code(), Some(65));
    let rows = str::from_utf8(&got.stdout)?.lines().map(|line| decoded::<Value>(line.as_bytes())).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(rows, [json!({"id": 1, "label": "before"}), json!({"id": 3, "label": "after"})]);
    Ok(())
}

#[tokio::test]
async fn csv_only_rejects_rows_with_populated_new_columns() -> Result<(), Failure> {
    let got = output(&["--format", "csv", "columns"]).await?;
    assert_eq!((got.status.code(), str::from_utf8(&got.stdout)?), (Some(65), "id\nfirst\nsecond\nlast\n"));
    Ok(())
}

#[rstest]
#[case::grid("grid")]
#[case::csv("csv")]
#[case::jsonl("jsonl")]
#[tokio::test]
async fn empty_stream_has_no_rows_or_decoration(#[case] format: &str) -> Result<(), Failure> {
    let got = output(&["--format", format, "rows", "--count", "0"]).await?;
    assert_eq!((got.status.code(), got.stdout), (Some(0), Vec::new()));
    Ok(())
}

#[tokio::test]
async fn empty_json_is_a_delimited_array() -> Result<(), Failure> {
    let got = output(&["--format", "json", "rows", "--count", "0"]).await?;
    assert_eq!((got.status.code(), got.stdout.as_slice()), (Some(0), b"[]\n".as_slice()));
    Ok(())
}
