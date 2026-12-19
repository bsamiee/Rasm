use core::str;

use rstest::rstest;
use serde_json::{Value, json};

use super::{csv_records, stdout};
use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn json_array(bytes: &[u8]) -> Result<Vec<Value>, Failure> {
    let mut decoder = serde_json::Deserializer::from_slice(bytes);
    let rows = serde_path_to_error::deserialize(&mut decoder)?;
    decoder.end()?;
    Ok(rows)
}

#[rstest]
#[case::batch_edge(256)]
#[case::multiple_batches(257)]
#[tokio::test]
async fn json_is_one_complete_array(#[case] count: usize) -> Result<(), Failure> {
    let got = stdout(&["--format", "json", "rows", "--count", &count.to_string()], 0).await?;
    assert_eq!(json_array(&got)?, Vec::from_fn(count, |id| json!({"id": id, "label": "oak"})));
    Ok(())
}

fn json_lines(bytes: &[u8]) -> Result<Vec<Value>, Failure> { Ok(str::from_utf8(bytes)?.lines().map(serde_json::from_str).collect::<Result<_, _>>()?) }

#[tokio::test]
async fn default_json_lines_keep_every_record_across_batch_boundary() -> Result<(), Failure> {
    let got = stdout(&["rows", "--count", "257"], 0).await?;
    let expected = Vec::from_fn(257, |id| json!({"id": id, "label": "oak"}));
    assert_eq!(json_lines(&got)?, expected);
    Ok(())
}

#[tokio::test]
async fn csv_writes_one_header_and_all_rows_across_batches() -> Result<(), Failure> {
    let got = stdout(&["--format", "csv", "rows", "--count", "257"], 0).await?;
    let header = csv::StringRecord::from(["id", "label"].as_slice());
    let expected = core::iter::once(header).chain((0..257).map(|id| csv::StringRecord::from([id.to_string().as_str(), "oak"].as_slice()))).collect::<Vec<_>>();
    assert_eq!(csv_records(&got)?, expected);
    Ok(())
}

#[rstest]
#[case::array("json", json_array)]
#[case::lines("jsonl", json_lines)]
#[tokio::test]
async fn json_formats_reject_only_the_bad_item(
    #[case] format: &str,
    #[case] decode: fn(&[u8]) -> Result<Vec<Value>, Failure>,
    #[values("item-failure", "partial")] scenario: &str,
) -> Result<(), Failure> {
    let got = stdout(&["--format", format, scenario], 65).await?;
    assert_eq!(decode(&got)?, [json!({"id": 1, "label": "before"}), json!({"id": 3, "label": "after"})]);
    Ok(())
}

#[tokio::test]
async fn csv_only_rejects_rows_with_populated_new_columns() -> Result<(), Failure> {
    assert_eq!(stdout(&["--format", "csv", "columns"], 65).await?, b"id\nfirst\nsecond\nlast\n");
    Ok(())
}

#[rstest]
#[case::grid("grid", b"")]
#[case::csv("csv", b"")]
#[case::jsonl("jsonl", b"")]
#[case::json("json", b"[]\n")]
#[tokio::test]
async fn empty_stream_uses_format_delimiters_only(#[case] format: &str, #[case] expected: &[u8]) -> Result<(), Failure> {
    assert_eq!(stdout(&["--format", format, "rows", "--count", "0"], 0).await?, expected);
    Ok(())
}
