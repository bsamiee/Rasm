use core::assert_matches;

use itertools::Itertools as _;
use rasm_mcp::{Call, Report, Row};
use rmcp::handler::server::tool::IntoCallToolResult as _;
use rmcp::model::{CallToolResponse, JsonObject, object};
use serde_json::json;

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn rendered(report: Report) -> Result<String, Failure> {
    match report.into_call_tool_result()? {
        CallToolResponse::Complete(result) => Ok(result.content.iter().filter_map(|block| block.as_text()).map(|block| block.text.as_str()).collect()),
        _ => Err(Failure::Missing(Missing::CompleteCallToolResponse)),
    }
}

#[test]
fn report_renders_nested_multiline_rows_facts_and_calls() -> Result<(), Failure> {
    let call = Call { name: "inspect".into(), arguments: object(json!({ "id": 7 })) };
    let child = Row::new(["detail"]).value("line1\nline2").facts(["ok"]);
    let root = Row::new(["item", "7"]).value("ready").facts(["size=12"]).call(call).rows([child]);
    let text = rendered(Report::from_iter([root]))?;
    assert_eq!(text, "item 7: ready, size=12 - inspect {\"id\":7}\n  detail: line1\n    line2, ok", "nested multiline layout");
    Ok(())
}

#[test]
fn report_prunes_by_cut_level_and_appends_overflow_notice_past_budget() -> Result<(), Failure> {
    let detail = "x".repeat(400);
    let rows = (0..25).map(|idx| {
        let low = Row::new([format_args!("low {idx}")]).value(&detail).cut(0);
        let mid = Row::new([format_args!("mid {idx}")]).value("kept").cut(1);
        Row::new([format_args!("row {idx}")]).rows([low, mid])
    });
    let pruned = rendered(Report::from_iter(rows))?;
    let lines = pruned.lines().collect::<Vec<_>>();
    assert!(!lines.iter().any(|line| line.starts_with("  low ")), "all cut-level 0 rows pruned to fit budget");
    assert_eq!(
        lines.iter().filter(|line| line.starts_with("  mid ")).copied().collect::<Vec<_>>(),
        (0..25).map(|idx| format!("  mid {idx}: kept")).collect::<Vec<_>>(),
        "all cut-level 1 rows retained"
    );
    assert!(pruned.chars().count() <= 6000, "pruned output fits inside 6000-char budget");

    let uncut = (0..40).map(|idx| Row::new([format_args!("big {idx}")]).value("y".repeat(300)));
    let overflowed = rendered(Report::from_iter(uncut))?;
    let expected = format!("{}\nmore: 21 rows past the answer budget", (0..19).format_with("\n", |idx, line| line(&format_args!("big {idx}: {}", "y".repeat(300)))));
    assert_eq!(overflowed, expected, "hard overflow identifies the actual hidden row count");
    Ok(())
}

#[test]
fn row_page_cuts_off_at_budget_and_handles_empty_input() {
    let make_call = |cursor: Option<&usize>| Call { name: "list".into(), arguments: cursor.map_or_else(JsonObject::new, |after| object(json!({ "after": after }))) };
    let (empty_row, empty_kept) = Row::new(["items"]).page(core::iter::empty::<(usize, Row)>(), make_call);
    assert_eq!(empty_kept, None, "empty page keeps no cursor");
    assert_matches!(empty_row.call, Some(Call { name, arguments }) if name == "list" && arguments.is_empty(), "empty page uses None call");

    let entries = (0..50).map(|idx| (idx, Row::new([format_args!("entry {idx}")]).value("z".repeat(300))));
    let (paged, last) = Row::new(["items"]).page(entries, make_call);
    assert_eq!(last, Some(18), "the 20th row would exceed the budget");
    assert_eq!(paged.rows.iter().map(|row| row.head.clone()).collect::<Vec<_>>(), (0..19).map(|idx| format!("entry {idx}")).collect::<Vec<_>>());
    assert_eq!(paged.call.map(|call| call.arguments), Some(object(json!({"after": 18}))), "page call carries last cursor");
}
