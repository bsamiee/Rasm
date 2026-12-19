use core::str;

use super::{csv_records, stdout};
use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[tokio::test]
async fn csv_flattens_named_nested_values_and_keeps_null_cells_empty() -> Result<(), Failure> {
    let got = stdout(&["--format", "csv", "nested"], 0).await?;
    assert_eq!(csv_records(&got)?, [
        csv::StringRecord::from(["title", "dimension.height", "dimension.units", "absent", "state.Ready.code", "labels.zone"].as_slice()),
        csv::StringRecord::from(["梁", "42", "mm", "", "7", "🟢"].as_slice()),
    ]);
    Ok(())
}

#[tokio::test]
async fn positional_grid_preserves_columns_and_aligns_numbers() -> Result<(), Failure> {
    let got = stdout(&["--format", "grid", "tuple"], 0).await?;
    insta::assert_snapshot!(str::from_utf8(&got)?, @"
    ┌────┬──────┐
    │  2 ┆ beam │
    │ 19 ┆ post │
    └────┴──────┘
    ");
    Ok(())
}

#[tokio::test]
async fn grid_keeps_line_breaks_but_represents_tabs_as_text() -> Result<(), Failure> {
    let got = stdout(&["--format", "grid", "rows", "--text=a\tb\nc"], 0).await?;
    insta::assert_snapshot!(str::from_utf8(&got)?, @r"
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
    let got = stdout(&["--format", "grid", "rows", "--text=\u{7}"], 0).await?;
    assert_eq!(str::from_utf8(&got)?.lines().nth(3), Some(r"│  0 ┆ \u{7} │"));
    Ok(())
}

#[tokio::test]
async fn positional_csv_has_no_synthetic_header() -> Result<(), Failure> {
    assert_eq!(stdout(&["--format", "csv", "tuple"], 0).await?, b"2,beam\n19,post\n");
    Ok(())
}

#[tokio::test]
async fn csv_represents_nonfinite_numbers_as_empty_cells() -> Result<(), Failure> {
    assert_eq!(stdout(&["--format", "csv", "nonfinite"], 0).await?, b"nan,positive,negative\n,,\n");
    Ok(())
}

#[tokio::test]
async fn csv_preserves_quoted_multiline_unicode_text() -> Result<(), Failure> {
    let text = "梁,\"beam\"\r\n\t🟢";
    let got = stdout(&["--format", "csv", "rows", &format!("--text={text}")], 0).await?;
    assert_eq!(csv_records(&got)?, [csv::StringRecord::from(["id", "label"].as_slice()), csv::StringRecord::from(["0", text].as_slice())]);
    Ok(())
}
