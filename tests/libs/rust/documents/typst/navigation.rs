use core::assert_matches;
use core::panic::Location;

use rasm_typst::{Change, TypstError};
use rstest::rstest;
use typst::World as _;
use typst::foundations::Bytes;
use typst::syntax::{LinkedNode, Side};
use typst_layout::PagedDocument;

use crate::errors::Failure;
use crate::fixture::{file_id, project};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn reference_edits_follow_bound_imports_through_shadowing_and_preserve_the_previous_revision() -> Result<(), Failure> {
    let text = r#"🧭 #import "price.typ" as costs: tax, tax as fee
#let charge(tax) = tax + 1
#let options = (tax: tax)
#if false [#tax #costs.tax] else [#costs.tax]
#metadata((options.tax, charge(tax), fee)) <results>
#let tax = tax + 9
#tax"#;
    let mut editor = project(text)?.into_editor();
    let price = file_id("price.typ")?;
    let sheet = "#let tax = 3\n#let total = tax + 1";
    editor.revise([Change::Write { file: price, bytes: Some(Bytes::from_string(sheet)) }])?;
    let before = editor.compile::<PagedDocument>()?;
    let source = before.world.source(editor.main)?;
    let cursor = text.find("costs.tax").ok_or(Location::caller())? + "costs.".len();
    let selected = LinkedNode::new(source.root()).leaf_at(cursor, Side::After).ok_or(Location::caller())?;
    let references = before.world.references(selected.span()).ok_or(Location::caller())?;
    assert_eq!(references.definition.span.id(), Some(price));
    assert_eq!(references.definition.v, "tax");
    references.rename(&mut editor, "duty-rate")?;
    let after = editor.compile::<PagedDocument>()?;
    assert_eq!(after.world.source(price)?.text(), "#let duty-rate = 3\n#let total = duty-rate + 1");
    assert_eq!(
        after.world.source(editor.main)?.text(),
        r#"🧭 #import "price.typ" as costs: duty-rate, duty-rate as fee
#let charge(tax) = tax + 1
#let options = (tax: duty-rate)
#if false [#duty-rate #costs.duty-rate] else [#costs.duty-rate]
#metadata((options.tax, charge(duty-rate), fee)) <results>
#let tax = duty-rate + 9
#tax"#
    );
    assert_eq!(before.world.source(price)?.text(), sheet);
    assert_eq!(before.world.source(editor.main)?.text(), text);
    Ok(())
}

#[test]
fn named_arguments_follow_a_closure_through_an_alias_but_leave_the_default_and_other_callees_alone() -> Result<(), Failure> {
    let text = "#let scale = 3
#let price(scale: scale) = scale * 2
#let other(scale: 1) = scale
#let apply = price
#metadata((apply(scale: scale), other(scale: scale))) <totals>";
    let before = project(text)?.compile::<PagedDocument>()?;
    let main = before.world.main;
    let source = before.world.source(main)?;
    let cursor = text.find("apply(").ok_or(Location::caller())? + "apply(".len();
    let label = LinkedNode::new(source.root()).leaf_at(cursor, Side::After).ok_or(Location::caller())?;
    let references = before.world.references(label.span()).ok_or(Location::caller())?;
    let mut editor = before.world.editor();
    references.rename(&mut editor, "factor")?;
    let after = editor.compile::<PagedDocument>()?;
    assert_eq!(
        after.world.source(main)?.text(),
        "#let scale = 3
#let price(factor: scale) = factor * 2
#let other(scale: 1) = scale
#let apply = price
#metadata((apply(factor: scale), other(scale: scale))) <totals>"
    );
    Ok(())
}

#[test]
fn switching_a_transitive_import_invalidates_every_edit_even_when_the_selected_name_did_not_move() -> Result<(), Failure> {
    let text = "#import \"table.typ\": *\n#tax";
    let mut editor = project(text)?.into_editor();
    let [table, price, rates] = ["table.typ", "price.typ", "rates.typ"].try_map(file_id)?;
    let write = |file, content: &'static str| Change::Write { file, bytes: Some(Bytes::from_string(content)) };
    editor.revise([write(table, "#import \"price.typ\": *"), write(price, "#let tax = 1"), write(rates, "#let tax = 2")])?;
    let before = editor.compile::<PagedDocument>()?;
    let selected = before.world.source(editor.main)?;
    let span = LinkedNode::new(selected.root()).rightmost_leaf().ok_or(Location::caller())?.span();
    let proposal = before.world.references(span).ok_or(Location::caller())?;
    editor.revise([write(table, "#import \"rates.typ\": *")])?;
    assert_matches!(proposal.rename(&mut editor, "duty"), Err(TypstError::Stale { file }) if file == table);
    assert_eq!(editor.source(editor.main)?.text(), text);
    assert_eq!(editor.source(price)?.text(), "#let tax = 1");
    assert_eq!(editor.source(rates)?.text(), "#let tax = 2");
    let after = editor.compile::<PagedDocument>()?;
    let current = after.world.references(span).ok_or(Location::caller())?;
    assert_eq!(current.definition.span.id(), Some(rates));
    current.rename(&mut editor, "duty")?;
    assert_eq!(editor.source(editor.main)?.text(), "#import \"table.typ\": *\n#duty");
    assert_eq!(editor.source(rates)?.text(), "#let duty = 2");
    Ok(())
}

#[rstest]
#[case::parameter_captures_a_renamed_use("#let tax = 3\n#let bill(rate) = rate + tax\n#bill(8)")]
#[case::renamed_binding_captures_an_existing_use("#let rate = 3\n#let tax = 1\n#(tax + rate)")]
fn rename_reports_the_captured_reference_without_modifying_the_source(#[case] text: &'static str) -> Result<(), Failure> {
    let document = project(text)?.compile::<PagedDocument>()?;
    let main = document.world.main;
    let source = document.world.source(main)?;
    let cursor = text.find("tax").ok_or(Location::caller())?;
    let selected = LinkedNode::new(source.root()).leaf_at(cursor, Side::After).ok_or(Location::caller())?;
    let proposal = document.world.references(selected.span()).ok_or(Location::caller())?;
    let mut editor = document.world.editor();
    assert_matches!(proposal.rename(&mut editor, "rate"), Err(TypstError::Capture { span, .. }) if span.id() == Some(main));
    assert_eq!(editor.files.ids().len(), 0);
    Ok(())
}
