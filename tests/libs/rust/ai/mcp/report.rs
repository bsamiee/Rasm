use core::assert_matches;

use itertools::{Itertools as _, assert_equal};
use rasm_mcp::report::{Call, Report, Row};
use rmcp::model::{JsonObject, object};
use serde_json::json;

use crate::errors::Failure;
use crate::protocol::completed_text;

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn report_renders_nested_multiline_rows_facts_and_calls() -> Result<(), Failure> {
    let call = Call { name: "inspect".into(), arguments: object(json!({ "id": 7 })) };
    let child = Row::new(["detail"]).value("line1\nline2").facts(["ok"]);
    let root = Row::new(["item", "7"]).value("ready").facts(["size=12"]).call(call).rows([child]);
    let (_, text) = completed_text(Report::from_iter([root]))?;
    assert_eq!(text, "item 7: ready, size=12 - inspect {\"id\":7}\n  detail: line1\n    line2, ok", "nested multiline layout");
    Ok(())
}

#[test]
fn report_prunes_by_cut_level_and_appends_overflow_notice_past_budget() -> Result<(), Failure> {
    let detail = "x".repeat(400);
    let indices = 0..25;
    let rows = indices.clone().map(|idx| {
        let low = Row::new([format_args!("low {idx}")]).value(&detail).cut(0);
        let mid = Row::new([format_args!("mid {idx}")]).value("kept").cut(1);
        Row::new([format_args!("row {idx}")]).rows([low, mid])
    });
    let (_, pruned) = completed_text(Report::from_iter(rows))?;
    assert!(!pruned.lines().any(|line| line.starts_with("  low ")), "all cut-level 0 rows pruned to fit budget");
    assert_equal(pruned.lines().filter(|line| line.starts_with("  mid ")), indices.map(|idx| format!("  mid {idx}: kept")));
    assert!(pruned.chars().count() <= Report::DEFAULT_BUDGET, "pruned output fits inside the default character budget");

    let multibyte = "λ".repeat(300);
    let (total, shown) = (40, 19);
    let uncut = (0..total).map(|idx| Row::new([format_args!("big {idx}")]).value(&multibyte));
    let (_, overflowed) = completed_text(Report::from_iter(uncut))?;
    let expected = format!("{}\nmore: {} rows past the answer budget", (0..shown).format_with("\n", |idx, line| line(&format_args!("big {idx}: {multibyte}"))), total - shown);
    assert_eq!(overflowed, expected, "hard overflow identifies the actual hidden row count");
    Ok(())
}

#[test]
fn row_page_cuts_off_at_budget_and_handles_empty_input() {
    let make_call = |cursor: Option<&usize>| Call { name: "list".into(), arguments: cursor.map_or_else(JsonObject::new, |after| object(json!({ "after": after }))) };
    let (empty_row, empty_kept) = Row::new(["items"]).page(Report::DEFAULT_BUDGET, core::iter::empty::<(usize, Row)>(), make_call);
    assert_eq!(empty_kept, None, "empty page keeps no cursor");
    assert_matches!(empty_row.call, Some(Call { name, arguments }) if name == "list" && arguments.is_empty(), "empty page uses None call");

    let detail = "z".repeat(300);
    let entries = (0..50).map(|idx| (idx, Row::new([format_args!("entry {idx}")]).value(&detail)));
    let (paged, last) = Row::new(["items"]).page(Report::DEFAULT_BUDGET, entries, make_call);
    let shown = 0..19;
    assert_eq!(last, shown.clone().last(), "the 20th row would exceed the budget");
    assert_equal(paged.rows.iter().map(|row| row.head.as_str()), shown.map(|idx| format!("entry {idx}")));
    assert_eq!(paged.call.map(|call| call.arguments), Some(object(json!({"after": last}))), "page call carries last cursor");
}
