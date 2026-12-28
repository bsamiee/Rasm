use core::assert_matches;
use core::panic::Location;

use kurbo::{Point, Rect, Size};
use pdf_oxide::document::ReadingOrder;
use pdf_oxide::object::ObjectRef;
use pdf_oxide::structure::{CellScope, McidScope, TableDetectionConfig};
use pdf_writer::types::{StructRole, TableHeaderScope};
use pdf_writer::writers::StructTreeRoot;
use pdf_writer::{Finish as _, Name, Pdf, Ref, Str};
use rasm_pdf::extraction::tables::pages;
use rasm_pdf::{Document, PdfError};
use rstest::rstest;

use crate::errors::Failure;
use crate::fixtures::{RAW_SIZE, raw_pages};

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::horizontal("1 0 0 1 0 0", Point::new(156.0, 42.0))]
#[case::upright_after_rotation("0 1 -1 0 200 0", Point::new(22.0, 184.0))]
fn ruled_cells_select_the_source_word_in_display_points(#[case] matrix: &str, #[case] inside: Point) -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let sheet = format!(
        "q {matrix} cm
        20 20 m 20 110 l S 75 20 m 75 110 l S 130 20 m 130 110 l S 185 20 m 185 110 l S
        20 20 m 185 20 l S 20 50 m 185 50 l S 20 80 m 185 80 l S 20 110 m 185 110 l S
        BT /F1 10 Tf
        30 93 Td (Item) Tj 55 0 Td (Count) Tj 55 0 Td (Cost) Tj
        -110 -30 Td (Bolt) Tj 55 0 Td (12) Tj 55 0 Td (30) Tj
        -110 -30 Td (Nut) Tj 55 0 Td (12) Tj 55 0 Td (15) Tj ET Q"
    );
    let (tree, _) = raw_pages(&mut pdf, &mut ids, [200.0, 210.0], [sheet.as_bytes()], |_, page| {
        page.crop_box(pdf_writer::Rect::new(10.0, 20.0, 190.0, 200.0)).rotate(90).user_unit(2.0);
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    let document = Document::new(pdf.finish(), None)?;
    let mut requested = pages(&document, [4, 0], ReadingOrder::ContentStream, TableDetectionConfig::strict())?;
    assert_matches!(requested.next(), Some(Err(error)) if matches!(error.source, PdfError::Page { index: 4, count: 1 }));
    let extracted = requested.next().ok_or(Location::caller())??;
    assert_eq!(extracted.text.size, Size::new(360.0, 360.0));
    let found = extracted.selection(Rect::from_center_size(inside, (2.0, 2.0))).collect::<Vec<_>>();
    let [cell] = found.as_array::<1>().ok_or(Location::caller())?;
    assert_matches!(cell.table.tagged, None);
    assert_eq!(cell.source.text, "Item");
    assert_matches!(cell.ranges, [bytes] if cell.page.text.as_ref().get(bytes.clone()) == Some("Item"));
    assert!(cell.regions().any(|[origin, _, opposite, _]| Rect::from_points(origin, opposite).contains(inside)));
    let amounts = extracted.cells().filter(|candidate| candidate.source.text == "12").collect::<Vec<_>>();
    let [first, second] = amounts.as_array::<2>().ok_or(Location::caller())?;
    assert_ne!(first.ranges, second.ranges);
    let disabled = TableDetectionConfig { enabled: false, ..TableDetectionConfig::strict() };
    assert_eq!(pages(&document, [0], ReadingOrder::ContentStream, disabled)?.next().ok_or(Location::caller())??.tables.len(), 0);
    Ok(())
}

#[test]
fn a_tagged_cell_links_its_header_and_each_form_placement_with_the_same_local_id_as_the_page() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [root, table, titles, data, header, name, price, form, font] = core::array::from_fn(|_| ids.bump());
    pdf.type1_font(font).base_font(Name(b"Helvetica"));
    pdf.form_xobject(form, b"/Span << /MCID 0 >> BDC BT /F1 10 Tf 0 0 Td (42) Tj ET EMC")
        .bbox(pdf_writer::Rect::new(0.0, 0.0, 30.0, 15.0))
        .struct_parents(1)
        .resources()
        .fonts()
        .pair(Name(b"F1"), font);
    let stream = b"/TH << /MCID 0 >> BDC BT /F1 10 Tf 20 80 Td (Invoice) Tj ET EMC
        /TD << /MCID 1 >> BDC BT /F1 10 Tf 20 40 Td (Bolt) Tj ET EMC
        q 1 0 0 1 90 40 cm /Price Do Q q 1 0 0 1 150 40 cm /Price Do Q";
    let (tree, [page_id]) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [stream], |_, page| {
        let mut resources = page.struct_parents(0).resources();
        resources.fonts().pair(Name(b"F1"), font);
        resources.x_objects().pair(Name(b"Price"), form);
    })?;
    pdf.struct_element(table).kind(StructRole::Table).parent(root).children().struct_element(titles).struct_element(data);
    pdf.struct_element(titles).kind(StructRole::TR).parent(table).child(header);
    pdf.struct_element(data).kind(StructRole::TR).parent(table).children().struct_element(name).struct_element(price);
    let mut title = pdf.struct_element(header);
    title.kind(StructRole::TH).parent(titles).page(page_id).id(Str(b"head")).pair(Name(b"K"), 0);
    title.attributes().push().table().col_span(2).scope(TableHeaderScope::Column);
    title.finish();
    pdf.struct_element(name).kind(StructRole::TD).parent(data).page(page_id).pair(Name(b"K"), 1);
    let mut value = pdf.struct_element(price);
    value.kind(StructRole::TD).parent(data).marked_content_child().page(page_id).stream(form).marked_content_id(0);
    value.attributes().push().table().headers().item(Str(b"head"));
    value.finish();
    pdf.indirect(root).start::<StructTreeRoot<'_>>().child(table);
    let mut catalog = pdf.catalog(ids.bump());
    catalog.pages(tree).pair(Name(b"StructTreeRoot"), root);
    catalog.mark_info().marked(true);
    catalog.finish();
    let document = Document::new(pdf.finish(), None)?;
    let page = pages(&document, [0], ReadingOrder::Structure, TableDetectionConfig::default())?.next().ok_or(Location::caller())??;
    let cells = page.cells().collect::<Vec<_>>();
    let [heading, item, amount] = cells.as_array::<3>().ok_or(Location::caller())?;
    assert_eq!(heading.source.colspan, 2);
    assert_eq!(heading.tag.and_then(|tag| tag.scope), Some(CellScope::Column));
    assert_eq!([item, amount].map(|cell| cell.headers().map(|label| label.source.text.as_str()).collect::<Vec<_>>()), [["Invoice"], ["Invoice"]]);
    assert_eq!(amount.ranges.iter().map(|bytes| amount.page.text.as_ref().get(bytes.clone())).collect::<Vec<_>>(), [Some("42"), Some("42")]);
    assert_eq!(amount.ranges, page.text.marked(McidScope::Form(ObjectRef::new(form.get().try_into()?, 0)), 0));
    assert_eq!(heading.ranges, page.text.marked(McidScope::Page(0), 0));
    assert_eq!(amount.regions().count(), 4);
    assert_eq!(page.selection(Rect::new(120.0, 50.0, 130.0, 60.0)).count(), 0);
    Ok(())
}
