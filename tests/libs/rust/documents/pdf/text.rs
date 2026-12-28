use core::assert_matches;
use core::panic::Location;

use kurbo::{Point, Rect, Size};
use pdf_oxide::document::ReadingOrder;
use pdf_writer::{Name, Pdf, Ref};
use rasm_pdf::extraction::text::{Matching, pages};
use rasm_pdf::{Document, PdfError};

use crate::errors::Failure;
use crate::fixtures::{RAW_SIZE, raw_pages, raw_pdf};

#[test]
fn search_resolves_unicode_and_wraps_in_original_byte_ranges() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let font = ids.bump();
    pdf.type1_font(font).base_font(Name(b"Helvetica")).encoding_predefined(Name(b"WinAnsiEncoding"));
    let stream = b"BT /F2 12 Tf 20 60 Td (Stra) Tj (\\337e) Tj 0 -18 Td (Caf\\351) Tj ET";
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [stream], |_, page| {
        page.resources().fonts().pair(Name(b"F2"), font);
    })?;
    pdf.catalog(ids.bump()).pages(tree);

    let document = Document::new(pdf.finish(), None)?;
    let page = pages(&document, [0], ReadingOrder::ContentStream)?.next().ok_or(Location::caller())?.map_err(|error| error.source)?;
    assert_eq!(page.as_ref(), "Straße\nCafé");
    let search = page.search(Matching { ignore_case: true, ignore_diacritics: true });
    assert_matches!(search.matches("STRASSE CAFE").as_slice(), [range] if search.page.as_ref().get(range.clone()) == Some("Straße\nCafé"));
    assert_matches!(page.search(Matching::default()).matches("fe\u{301}").as_slice(), [range] if page.as_ref().get(range.clone()) == Some("fé"));
    assert_matches!(search.matches("ss").as_slice(), [range] if page.as_ref().get(range.clone()) == Some("ß") && page.regions(range.clone()).count() == 1);
    assert!(page.search(Matching { ignore_case: true, ..Matching::default() }).matches("cafe").is_empty());
    assert!(search.matches(" \t ").is_empty());
    assert_eq!(search.as_ref(), "strasse cafe");
    assert_eq!(search.original_range(4..5), Some(4..6));
    Ok(())
}

#[test]
fn selection_uses_cropped_rotated_page_points_and_the_glyph_advance() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let stream = b"BT /F1 12 Tf 20 60 Td (ABCD) Tj ET";
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [stream], |_, page| {
        page.crop_box(pdf_writer::Rect::new(10.0, 10.0, 180.0, 85.0)).rotate(90).user_unit(2.0);
    })?;
    pdf.catalog(ids.bump()).pages(tree);

    let document = Document::new(pdf.finish(), None)?;
    let page = pages(&document, [0], ReadingOrder::TopToBottom)?.next().ok_or(Location::caller())?.map_err(|error| error.source)?;
    assert_eq!(page.size, Size::new(150.0, 340.0));
    let located = page.hit(Point::new(110.0, 24.0), 0.0).ok_or(Location::caller())?;
    assert_eq!(page.as_ref().get(located.clone()), Some("A"));
    assert_eq!(page.selection(Rect::new(105.0, 21.0, 115.0, 28.0)).collect::<Vec<_>>(), [located]);
    assert_eq!(page.hit(Point::new(10.0, 24.0), 1.0), None);
    Ok(())
}

#[test]
fn selection_does_not_hit_empty_space_inside_a_rotated_glyph_bounding_box() -> Result<(), Failure> {
    let document = raw_pdf([b"BT /F1 20 Tf 0.7071068 0.7071068 -0.7071068 0.7071068 72 45 Tm (AB) Tj ET"])?;
    let page = pages(&document, [0], ReadingOrder::ContentStream)?.next().ok_or(Location::caller())?.map_err(|error| error.source)?;
    let [origin, along, opposite, across] = page.regions(0..1).next().ok_or(Location::caller())?;
    assert!(along.x > origin.x && along.y < origin.y);
    assert!(across.x < origin.x && across.y < origin.y);
    assert_eq!(page.hit(origin.midpoint(opposite), 0.0), Some(0..1));
    assert_eq!(page.hit(Point::new(across.x, opposite.y), 0.0), None);
    Ok(())
}

#[test]
fn cropped_text_keeps_visible_glyphs_from_a_partly_hidden_run() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let stream = b"BT /F1 12 Tf 20 60 Td (ABCD) Tj 110 0 Td (off crop) Tj ET";
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [stream], |_, page| {
        page.crop_box(pdf_writer::Rect::new(29.0, 10.0, 50.0, 85.0)).rotate(90).user_unit(2.0);
    })?;
    pdf.catalog(ids.bump()).pages(tree);

    let document = Document::new(pdf.finish(), None)?;
    let page = pages(&document, [0], ReadingOrder::ContentStream)?.next().ok_or(Location::caller())?.map_err(|error| error.source)?;
    assert_eq!(page.as_ref(), "BCD");
    let search = page.search(Matching::default());
    assert!(search.matches("A").is_empty());
    assert!(search.matches("off crop").is_empty());
    assert_eq!(search.matches("BC"), [0..2]);
    assert_eq!(page.hit(Point::new(110.0, -2.0), 10.0), None);
    Ok(())
}

#[test]
fn actual_text_covers_its_painted_run_for_partial_matches() -> Result<(), Failure> {
    let document = raw_pdf([b"BT /F1 12 Tf 20 60 Td /Span << /ActualText (alternate wording) >> BDC (shape) Tj EMC ET"])?;
    let page = pages(&document, [0], ReadingOrder::ContentStream)?.next().ok_or(Location::caller())?.map_err(|error| error.source)?;
    assert_eq!(page.as_ref(), "alternate wording");
    let entire = page.regions(0..page.as_ref().len()).collect::<Vec<_>>();
    assert_matches!(page.search(Matching::default()).matches("wording").as_slice(), [range] if page.regions(range.clone()).collect::<Vec<_>>() == entire);
    assert_eq!(entire.len(), 1);
    Ok(())
}

#[test]
fn text_pages_keep_requested_identity_and_page_errors() -> Result<(), Failure> {
    let document = raw_pdf([b"BT /F1 12 Tf 20 60 Td (first) Tj ET", b"BT /F1 12 Tf 20 60 Td (second) Tj ET"])?;
    let outcomes = pages(&document, [1, 5, 0, 1], ReadingOrder::TopToBottom)?.collect::<Vec<_>>();
    assert_matches!(outcomes.as_slice(), [Ok(second), Err(error), Ok(first), Ok(again)]
        if second.index == 1 && second.as_ref() == "second" && first.as_ref() == "first" &&
        again.as_ref() == second.as_ref() && matches!(error.source, PdfError::Page { index: 5, count: 2 }));
    Ok(())
}
