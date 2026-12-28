use core::panic::Location;

use pdf_oxide::document::ReadingOrder;
use rasm_pdf::Document;
use rasm_pdf::extraction::text::{Matching, Text, pages};
use rasm_pdf::proofs::text::{Change, Options, differences};

use crate::errors::Failure;
use crate::fixtures::raw_pdf;

// --- [FIXTURES] ------------------------------------------------------------------------

fn read(document: &Document) -> Result<Vec<Text>, Failure> {
    Ok(pages(document, 0..document.page_count(), ReadingOrder::ContentStream)?.collect::<Result<_, _>>()?)
}

fn passages<'text>(change: &Change<'text>) -> Result<[Vec<(usize, &'text str)>; 2], Failure> {
    [&change.before, &change.after].try_map(|side| {
        side.iter().map(|passage| Ok((passage.page.index, passage.text().ok_or(Location::caller())?))).collect::<Result<Vec<_>, Failure>>()
    })
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn reflow_can_be_ignored_or_reported_at_its_page_and_line_boundaries() -> Result<(), Failure> {
    let [before, after] = [
        raw_pdf([b"BT /F1 12 Tf 20 60 Td (alpha beta gamma) Tj ET"])?,
        raw_pdf([b"BT /F1 12 Tf 20 60 Td (alpha) Tj 0 -20 Td (beta) Tj ET", b"BT /F1 12 Tf 20 60 Td (gamma) Tj ET"])?,
    ].try_map(|document| read(&document))?;

    assert!(differences([&before, &after], Options::default()).next().is_none());
    let changes = differences([&before, &after], Options { preserve_breaks: true, ..Options::default() }).collect::<Vec<_>>();
    let [line, page] = changes.as_array::<2>().ok_or(Location::caller())?;
    assert_eq!(passages(line)?, [vec![(0, "")], vec![(0, "\n")]]);
    assert_eq!(passages(page)?, [vec![(0, "")], vec![(1, "")]]);
    assert_eq!(line.before[0].bytes, 6..6);
    assert_eq!(page.before[0].bytes, 11..11);
    assert_eq!(page.after[0].bytes, 0..0);
    Ok(())
}

#[test]
fn a_replacement_keeps_each_page_range_and_its_display_geometry() -> Result<(), Failure> {
    let [before, after] = [
        raw_pdf([b"BT /F1 12 Tf 20 60 Td (alpha red) Tj ET", b"BT /F1 12 Tf 20 60 Td (blue end) Tj ET"])?,
        raw_pdf([b"BT /F1 12 Tf 20 60 Td (alpha green end) Tj ET"])?,
    ].try_map(|document| read(&document))?;

    let changes = differences([&before, &after], Options::default()).collect::<Vec<_>>();
    let [change] = changes.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(passages(change)?, [vec![(0, "red"), (1, "blue")], vec![(0, "green")]]);
    assert_eq!(change.before.iter().map(|range| range.regions().count()).collect::<Vec<_>>(), [3, 4]);
    assert_eq!(change.after[0].regions().count(), 5);
    Ok(())
}

#[test]
fn insertion_anchors_before_the_next_token_and_deletion_at_the_end() -> Result<(), Failure> {
    let [before, after] = [
        raw_pdf([b"BT /F1 12 Tf 20 60 Td (alpha beta tail) Tj ET"])?,
        raw_pdf([b"BT /F1 12 Tf 20 60 Td (head alpha beta) Tj ET"])?,
    ].try_map(|document| read(&document))?;

    let changes = differences([&before, &after], Options::default()).collect::<Vec<_>>();
    let [inserted, deleted] = changes.as_array::<2>().ok_or(Location::caller())?;
    assert_eq!(passages(inserted)?, [vec![(0, "")], vec![(0, "head")]]);
    assert_eq!(inserted.before[0].bytes, 0..0);
    assert_eq!(inserted.before[0].regions().count(), 0);
    assert_eq!(passages(deleted)?, [vec![(0, "tail")], vec![(0, "")]]);
    assert_eq!(deleted.after[0].bytes, 15..15);
    Ok(())
}

#[test]
fn normalizing_unicode_keeps_actual_text_offsets_and_punctuation_edits() -> Result<(), Failure> {
    let [before, after] = [
        raw_pdf([b"BT /F1 12 Tf 20 60 Td /Span << /ActualText (Stra\\337e Caf\\351.) >> BDC (Strasse Cafe.) Tj EMC ET"])?,
        raw_pdf([b"BT /F1 12 Tf 20 60 Td (STRASSE CAFE?) Tj ET"])?,
    ].try_map(|document| read(&document))?;

    assert_eq!(before[0].as_ref(), "Straße Café.");
    let changes = differences([&before, &after], Options { matching: Matching { ignore_case: true, ignore_diacritics: true }, ..Options::default() }).collect::<Vec<_>>();
    let [change] = changes.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(passages(change)?, [vec![(0, ".")], vec![(0, "?")]]);
    assert_eq!(change.before[0].bytes, 13..14);
    Ok(())
}

