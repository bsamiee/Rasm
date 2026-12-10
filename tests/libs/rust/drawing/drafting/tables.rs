use core::assert_matches;
use core::num::NonZero;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use enum_map::enum_map;
use kurbo::{Point, Shape as _};
use nonempty_collections::nev;
use rasm_drafting::{Annotation, Cell, Column, Content, DraftingError, Geometry, Label, Rule, Table, draw};
use rasm_drawing::{Element, Placement, Width};
use rstest::rstest;

use crate::{Failure, black_pen, default_style, test_typesetter};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn cell(text: &str) -> Cell { Cell { content: Content::Label(Label { content: Arc::from(text), .. }), .. } }

#[test]
fn table_handles_colspan_rowspan_and_pagination_repeating_headers() -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let pen = black_pen(0.2)?;
    let two = NonZero::new(2).ok_or(Failure::Missing("nonzero"))?;
    let table = Table {
        at: Point::ORIGIN,
        columns: nev![Column { .. }, Column { width: Some(Width::try_new(18.0)?), .. }, Column { .. }],
        rows: nev![
            vec![Cell { content: Content::Label(Label { content: Arc::from("HDR"), .. }), columns: two, .. }, cell("VAL")],
            vec![cell("R1"), cell("A1"), cell("10")],
            vec![Cell { content: Content::Label(Label { content: Arc::from("SPAN"), .. }), rows: two, .. }, cell("A2"), cell("20")],
            vec![cell("A3"), cell("30")],
            vec![cell("R4"), cell("A4"), cell("40")],
        ],
        header: 1,
        rules: enum_map! {
            Rule::Border => Some(pen.clone()),
            Rule::Header => Some(black_pen(0.4)?),
            Rule::Rows => Some(pen.clone()),
            Rule::Columns => Some(pen.clone()),
        },
        height: Some(Width::try_new(16.0)?),
    };
    let drawn = draw(&mut typesetter, &style, Placement::default(), [Annotation::Table(Box::new(table))])?;
    let headers = drawn.graphics[0]
        .elements
        .iter()
        .filter_map(|element| match element {
            Element::Glyphs { run, .. } if run.text.as_ref() == "HDR" => Some(run.placement.as_coeffs()[4]),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(headers.len(), 3, "one repeated header in each of three pages");
    assert!(headers.windows(2).all(|positions| positions[1] > positions[0]), "page headers placed in separate horizontal segments: {headers:?}");
    let mut boxes = drawn.mask.contours().iter().map(|contour| contour.path.bounding_box()).collect::<Vec<_>>();
    boxes.sort_by(|left, right| left.x0.total_cmp(&right.x0));
    assert_eq!(boxes.len(), 3, "one disjoint wipeout mask per page");
    for pair in boxes.windows(2) {
        assert_abs_diff_eq!(pair[0].width(), pair[1].width(), epsilon = 1.0e-3);
        assert_abs_diff_eq!(pair[1].x0 - pair[0].x1, style.gap.into_inner(), epsilon = 1.0e-3);
    }
    let texts: Vec<String> = drawn.graphics[0]
        .elements
        .iter()
        .filter_map(|el| match el {
            Element::Glyphs { run, .. } => Some(run.text.to_string()),
            _ => None,
        })
        .collect();
    assert_eq!(texts, ["HDR", "VAL", "R1", "A1", "10", "HDR", "VAL", "SPAN", "A2", "20", "A3", "30", "HDR", "VAL", "R4", "A4", "40"]);
    let svg_paths = drawn.graphics[0]
        .elements
        .iter()
        .filter_map(|element| match element {
            Element::Stroke { path, .. } => Some(path.to_svg()),
            _ => None,
        })
        .collect::<Vec<_>>()
        .join("\n");
    insta::with_settings!({ prepend_module_to_snapshot => false }, {
        insta::assert_snapshot!("paginated-table-grid", svg_paths);
    });
    Ok(())
}

#[rstest]
#[case::rowspan_clamped_to_header(1, 2)]
#[case::header_larger_than_depth(5, 1)]
fn table_header_and_header_rowspan_clamp_to_existing_partition(#[case] header: usize, #[case] rowspan: u16) -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let table = Table {
        at: Point::ORIGIN,
        columns: nev![Column { width: Some(Width::try_new(30.0)?), .. }],
        rows: nev![vec![Cell { rows: NonZero::new(rowspan).ok_or(Failure::Missing("positive rowspan"))?, ..cell("HDR") }], vec![cell("BODY")]],
        header,
        rules: enum_map! { _ => None },
        height: None,
    };
    let drawn = draw(&mut typesetter, &style, Placement::default(), [Annotation::Table(Box::new(table))])?;
    let texts = drawn.graphics[0]
        .elements
        .iter()
        .filter_map(|element| match element {
            Element::Glyphs { run, .. } => Some(run.text.as_ref()),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(texts, ["HDR", "BODY"]);
    Ok(())
}

#[test]
fn table_refuses_overlapping_or_overflowing_cells_and_too_narrow_fixed_column() -> Result<(), Failure> {
    let mut typesetter = test_typesetter()?;
    let style = default_style()?;
    let two = NonZero::new(2).ok_or(Failure::Missing("nonzero"))?;

    let overflow = Table {
        at: Point::ORIGIN,
        columns: nev![Column { .. }, Column { .. }],
        rows: nev![vec![cell("A"), Cell { content: Content::Label(Label { content: Arc::from("WIDE"), .. }), columns: two, .. }]],
        header: 0,
        rules: enum_map! { _ => None },
        height: None,
    };
    let Err(overlap_errs) = draw(&mut typesetter, &style, Placement::default(), [Annotation::Table(Box::new(overflow))]) else {
        return Err(Failure::Missing("Overlap error"));
    };
    assert_matches!(
        overlap_errs.first(),
        DraftingError::Within { source, .. }
            if matches!(source.as_ref(), DraftingError::Within { source: inner, .. } if matches!(inner.as_ref(), DraftingError::Geometry(Geometry::Overlap)))
    );

    let too_narrow = Table { at: Point::ORIGIN, columns: nev![Column { width: Some(Width::try_new(0.5)?), .. }], rows: nev![vec![cell("X")]], header: 0, rules: enum_map! { _ => None }, height: None };
    let Err(gap_errs) = draw(&mut typesetter, &style, Placement::default(), [Annotation::Table(Box::new(too_narrow))]) else {
        return Err(Failure::Missing("Gap error"));
    };
    assert_matches!(
        gap_errs.first(),
        DraftingError::Within { source, .. }
            if matches!(source.as_ref(), DraftingError::Within { source: inner, .. } if matches!(inner.as_ref(), DraftingError::Geometry(Geometry::Gap)))
    );
    Ok(())
}
