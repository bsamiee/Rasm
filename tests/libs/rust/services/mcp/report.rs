use core::assert_matches;

use proptest::property_test;
use rasm_mcp::{Call, Report, Row};
use rmcp::handler::server::tool::IntoCallToolResult as _;
use rmcp::model::{CallToolResponse, JsonObject, object};
use serde_json::json;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn rendered(report: Report) -> Result<String, Failure> {
    let CallToolResponse::Complete(result) = report.into_call_tool_result()? else {
        return Err(Failure::Missing("complete call tool response"));
    };
    Ok(result.content.iter().filter_map(|block| block.as_text()).map(|block| block.text.as_str()).collect())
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
        let label = idx.to_string();
        let low = Row::new(["low", label.as_str()]).value(&detail).cut(0);
        let mid = Row::new(["mid", label.as_str()]).value("kept").cut(1);
        Row::new(["row", label.as_str()]).rows([low, mid])
    });
    let pruned = rendered(Report::from_iter(rows))?;
    assert!(!pruned.contains("low 0"), "cut level 0 pruned to fit budget");
    assert!(pruned.contains("mid 0: kept"), "cut level 1 retained once within budget");
    assert!(pruned.chars().count() <= 6000, "pruned output fits inside 6000-char budget");

    let uncut = (0..40).map(|idx| Row::new(["big", &idx.to_string()]).value("y".repeat(300)));
    let overflowed = rendered(Report::from_iter(uncut))?;
    assert!(overflowed.contains("more: ") && overflowed.contains("rows past the answer budget"), "hard overflow states hidden row count: {overflowed}");
    Ok(())
}

#[test]
fn row_page_cuts_off_at_budget_and_handles_empty_input() {
    let make_call = |cursor: Option<&usize>| Call {
        name: "list".into(),
        arguments: cursor.map_or_else(JsonObject::new, |after| object(json!({ "after": after }))),
    };
    let (empty_row, empty_kept) = Row::new(["items"]).page(core::iter::empty::<(usize, Row)>(), make_call);
    assert_eq!(empty_kept, None, "empty page keeps no cursor");
    assert_matches!(empty_row.call, Some(Call { name, arguments }) if name == "list" && arguments.is_empty(), "empty page uses None call");

    let entries = (0..50).map(|idx| (idx, Row::new(["entry", &idx.to_string()]).value("z".repeat(300))));
    let (paged, last) = Row::new(["items"]).page(entries, make_call);
    let last_idx = last.unwrap_or(0);
    assert!(last_idx > 0 && last_idx < 49, "page cuts off before exhausting all 50 oversized rows: {last_idx}");
    assert_eq!(paged.rows.len(), last_idx + 1, "kept row count matches returned cursor");
    assert_eq!(paged.call.as_ref().and_then(|call| call.arguments.get("after")), Some(&json!(last_idx)), "page call carries last cursor");
}

#[property_test]
fn report_never_panics_and_pruned_reports_respect_budget_or_emit_more_line(
    #[strategy = proptest::collection::vec((0_usize..3, 1_usize..400), 1..30)] specs: Vec<(usize, usize)>,
) {
    let rows = specs.into_iter().enumerate().map(|(idx, (cut_kind, len))| {
        let base = Row::new(["r", &idx.to_string()]).value("a".repeat(len));
        if cut_kind == 2 { base } else { base.cut(cut_kind) }
    });
    let text = rendered(Report::from_iter(rows))?;
    let bounded = text.chars().count() <= 6000 || text.contains("more:") || text.lines().count() == 1;
    proptest::prop_assert!(bounded, "rendered report obeys budget or emits overflow marker");
}
