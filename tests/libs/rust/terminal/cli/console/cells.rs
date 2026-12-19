use core::str;

use super::output;
use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test]
async fn csv_flattens_named_nested_values_and_keeps_null_cells_empty() -> Result<(), Failure> {
    let got = output(&["--format", "csv", "nested"]).await?;
    assert_eq!(got.status.code(), Some(0));
    let mut reader = csv::ReaderBuilder::new().has_headers(false).from_reader(got.stdout.as_slice());
    assert_eq!(reader.records().collect::<Result<Vec<_>, _>>()?, [
        csv::StringRecord::from(vec!["title", "dimension.height", "dimension.units", "absent", "state.Ready.code", "labels.zone"]),
        csv::StringRecord::from(vec!["梁", "42", "mm", "", "7", "🟢"]),
    ]);
    Ok(())
}

#[tokio::test]
async fn positional_grid_preserves_columns_and_aligns_numbers() -> Result<(), Failure> {
    let got = output(&["--format", "grid", "tuple"]).await?;
    assert_eq!(got.status.code(), Some(0));
    insta::assert_snapshot!(str::from_utf8(&got.stdout)?, @"
    ┌────┬──────┐
    │  2 ┆ beam │
    │ 19 ┆ post │
    └────┴──────┘
    ");
    Ok(())
}

#[tokio::test]
async fn grid_keeps_line_breaks_but_represents_tabs_as_text() -> Result<(), Failure> {
    let got = output(&["--format", "grid", "rows", "--text=a\tb\nc"]).await?;
    assert_eq!(got.status.code(), Some(0));
    insta::assert_snapshot!(str::from_utf8(&got.stdout)?, @r"
    ┌────┬───────┐
    │ id ┆ label │
    ╞════╪═══════╡
    │  0 ┆ a\tb  │
    │    ┆ c     │
    └────┴───────┘
    ");
    Ok(())
}

#[tokio::test]
async fn grid_displays_isolated_control_code_as_visible_text() -> Result<(), Failure> {
    let got = output(&["--format", "grid", "rows", "--text=\u{7}"]).await?;
    assert_eq!((got.status.code(), str::from_utf8(&got.stdout)?.lines().nth(3)), (Some(0), Some(r"│  0 ┆ \u{7} │")));
    Ok(())
}

#[tokio::test]
async fn positional_csv_has_no_synthetic_header() -> Result<(), Failure> {
    let got = output(&["--format", "csv", "tuple"]).await?;
    assert_eq!((got.status.code(), str::from_utf8(&got.stdout)?), (Some(0), "2,beam\n19,post\n"));
    Ok(())
}

#[tokio::test]
async fn csv_represents_nonfinite_numbers_as_empty_cells() -> Result<(), Failure> {
    let got = output(&["--format", "csv", "nonfinite"]).await?;
    assert_eq!((got.status.code(), str::from_utf8(&got.stdout)?), (Some(0), "nan,positive,negative\n,,\n"));
    Ok(())
}

#[tokio::test]
async fn csv_preserves_quoted_multiline_unicode_text() -> Result<(), Failure> {
    let text = "梁,\"beam\"\r\n\t🟢";
    let got = output(&["--format", "csv", "rows", &format!("--text={text}")]).await?;
    let mut reader = csv::Reader::from_reader(got.stdout.as_slice());
    let headers = reader.headers()?.clone();
    let rows = reader.records().collect::<Result<Vec<_>, _>>()?;
    assert_eq!((got.status.code(), headers, rows), (Some(0), csv::StringRecord::from(vec!["id", "label"]), vec![csv::StringRecord::from(vec!["0", text])]));
    Ok(())
}
