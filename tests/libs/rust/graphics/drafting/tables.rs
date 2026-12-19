use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use enum_map::enum_map;
use itertools::Itertools as _;
use kurbo::{Point, Shape as _};
use nonempty_collections::nev;
use rasm_drafting::tables::{Cell, Column, Rule, Table};
use rasm_drafting::text::Label;
use rasm_drafting::{Annotation, Content, DraftingError, Geometry};
use rstest::rstest;
use typed_floats::as_const;

use crate::errors::Failure;
use crate::{Drafting, black_pen, glyph_run, glyph_texts, stroke_path};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn cell(text: &str) -> Cell { Cell { content: Content::Label(Label { content: Arc::from(text), .. }), .. } }

#[test]
fn table_handles_colspan_rowspan_and_pagination_repeating_headers() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let pen = black_pen(as_const!(PositiveFinite, 0.2));
    let two = const { NonZero::new(2).unwrap() };
    let table = Table {
        at: Point::ORIGIN,
        columns: nev![Column { .. }, Column { width: Some(as_const!(PositiveFinite, 18.0)), .. }, Column { .. }],
        rows: nev![
            vec![Cell { columns: two, ..cell("HDR") }, cell("VAL")],
            vec![cell("R1"), cell("A1"), cell("10")],
            vec![Cell { rows: two, ..cell("SPAN") }, cell("A2"), cell("20")],
            vec![cell("A3"), cell("30")],
            vec![cell("R4"), cell("A4"), cell("40")],
        ],
        header: 1,
        rules: enum_map! {
            Rule::Border | Rule::Rows | Rule::Columns => Some(pen.clone()),
            Rule::Header => Some(black_pen(as_const!(PositiveFinite, 0.4))),
        },
        height: Some(as_const!(PositiveFinite, 16.0)),
    };
    let drawn = drafting.draw([Annotation::Table(Box::new(table))])?;
    let headers = drawn.graphics[0].elements.iter().filter_map(glyph_run).filter(|run| run.text.as_ref() == "HDR").map(|run| run.placement.as_coeffs()[4]).collect::<Vec<_>>();
    assert_eq!(headers.len(), 3, "one repeated header in each of three pages");
    assert!(headers.array_windows().all(|[before, after]| after > before), "page headers placed in separate horizontal segments: {headers:?}");
    let boxes = itertools::Itertools::sorted_by(drawn.mask.contours.iter().map(|contour| contour.path.bounding_box()), |left, right| left.x0.total_cmp(&right.x0)).collect::<Vec<_>>();
    assert_eq!(boxes.len(), 3, "one disjoint wipeout mask per page");
    boxes.array_windows().for_each(|[before, after]| {
        assert_abs_diff_eq!(before.width(), after.width(), epsilon = 1.0e-3);
        assert_abs_diff_eq!(after.x0 - before.x1, drafting.style.gap.get(), epsilon = 1.0e-3);
    });
    let elements = &drawn.graphics[0].elements;
    assert_eq!(glyph_texts(elements).collect::<Vec<_>>(), ["HDR", "VAL", "R1", "A1", "10", "HDR", "VAL", "SPAN", "A2", "20", "A3", "30", "HDR", "VAL", "R4", "A4", "40"]);
    let svg_paths = elements.iter().filter_map(stroke_path).map(|path| path.to_svg()).join("\n");
    insta::assert_snapshot!("paginated-table-grid", svg_paths);
    Ok(())
}

#[rstest]
#[case::rowspan_clamped_to_header(1, const { NonZero::new(2).unwrap() })]
#[case::header_larger_than_depth(5, NonZero::<u16>::MIN)]
fn table_header_and_header_rowspan_clamp_to_existing_partition(#[case] header: usize, #[case] rowspan: NonZero<u16>) -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let table = Table {
        at: Point::ORIGIN,
        columns: nev![Column { width: Some(as_const!(PositiveFinite, 30.0)), .. }],
        rows: nev![vec![Cell { rows: rowspan, ..cell("HDR") }], vec![cell("BODY")]],
        header,
        rules: enum_map! { _ => None },
        height: None,
    };
    let drawn = drafting.draw([Annotation::Table(Box::new(table))])?;
    assert_eq!(glyph_texts(&drawn.graphics[0].elements).collect::<Vec<_>>(), ["HDR", "BODY"]);
    Ok(())
}

#[test]
fn table_refuses_overlapping_or_overflowing_cells_and_too_narrow_fixed_column() -> Result<(), Failure> {
    let mut drafting = Drafting::new()?;
    let two = const { NonZero::new(2).unwrap() };

    let overflow = Table {
        at: Point::ORIGIN,
        columns: nev![Column { .. }, Column { .. }],
        rows: nev![vec![cell("A"), Cell { columns: two, ..cell("WIDE") }]],
        header: 0,
        rules: enum_map! { _ => None },
        height: None,
    };
    let overlap_errs = drafting.draw([Annotation::Table(Box::new(overflow))]).err().ok_or(Location::caller())?;
    assert_matches!(overlap_errs.first(), DraftingError::Within { source: DraftingError::Within { source: DraftingError::Geometry(Geometry::Overlap), .. }, .. });

    let too_narrow =
        Table { at: Point::ORIGIN, columns: nev![Column { width: Some(as_const!(PositiveFinite, 0.5)), .. }], rows: nev![vec![cell("X")]], header: 0, rules: enum_map! { _ => None }, height: None };
    let gap_errs = drafting.draw([Annotation::Table(Box::new(too_narrow))]).err().ok_or(Location::caller())?;
    assert_matches!(gap_errs.first(), DraftingError::Within { source: DraftingError::Within { source: DraftingError::Geometry(Geometry::Gap), .. }, .. });
    Ok(())
}
