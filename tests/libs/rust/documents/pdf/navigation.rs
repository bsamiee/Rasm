use core::assert_matches;
use std::sync::Arc;

use kurbo::{Rect, Size};
use pdf_oxide::extractors::{PageLabelRange, PageLabelStyle};
use pdf_oxide::{Destination, OutlineItem};
use rasm_drawing::pages::Layer;
use rasm_pdf::{Navigation, Options, PdfError, Refusal, Subject, author, label, read};
use rstest::rstest;

use crate::{Failure, Missing, base_options, rect_fill, simple_page};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::alpha_upper_first(PageLabelStyle::AlphaUpper, 1, None, 0, Some("A"))]
#[case::alpha_upper_z(PageLabelStyle::AlphaUpper, 26, None, 0, Some("Z"))]
#[case::alpha_upper_aa(PageLabelStyle::AlphaUpper, 27, None, 0, Some("AA"))]
#[case::alpha_upper_aaa(PageLabelStyle::AlphaUpper, 53, None, 0, Some("AAA"))]
#[case::alpha_lower_aa(PageLabelStyle::AlphaLower, 27, None, 0, Some("aa"))]
#[case::none_prefix_only(PageLabelStyle::None, 1, Some("Cover"), 0, Some("Cover"))]
#[case::alpha_zero_is_invalid(PageLabelStyle::AlphaUpper, 0, None, 0, None)]
#[case::decimal_overflow(PageLabelStyle::Decimal, u32::MAX, None, 1, None)]
fn label_formats_iso_styles_and_repeated_letter_tables(#[case] style: PageLabelStyle, #[case] start: u32, #[case] prefix: Option<&str>, #[case] page: usize, #[case] want: Option<&str>) {
    let range = PageLabelRange { prefix: prefix.map(str::to_owned), ..PageLabelRange::new(0).with_style(style).with_start_value(start) };
    assert_eq!(label(&[range], page).as_deref(), want);
}

#[test]
fn label_returns_none_for_empty_ranges_and_falls_back_before_first_range() {
    assert_eq!(label(&[], 0), None);
    let ranges = vec![PageLabelRange::new(2).with_style(PageLabelStyle::AlphaUpper).with_start_value(1)];
    assert_eq!(label(&ranges, 0).as_deref(), Some("1"));
    assert_eq!(label(&ranges, 1).as_deref(), Some("2"));
    assert_eq!(label(&ranges, 2).as_deref(), Some("A"));
    assert_eq!(label(&ranges, 3).as_deref(), Some("B"));
}

#[test]
fn navigation_round_trips_outline_hierarchy_and_labels_and_enforces_refusals() -> Result<(), Failure> {
    let pages = [
        simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("L"), elements: vec![rect_fill(Rect::new(10.0, 10.0, 40.0, 40.0), [0.1, 0.2, 0.3])?], .. }])?,
        simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("L"), elements: vec![rect_fill(Rect::new(10.0, 10.0, 40.0, 40.0), [0.3, 0.2, 0.1])?], .. }])?,
        simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("L"), elements: vec![rect_fill(Rect::new(10.0, 10.0, 40.0, 40.0), [0.2, 0.3, 0.1])?], .. }])?,
    ];
    let labels =
        vec![PageLabelRange::new(0).with_style(PageLabelStyle::RomanLower).with_start_value(1), PageLabelRange::new(1).with_style(PageLabelStyle::Decimal).with_prefix("S-").with_start_value(1)];
    let outline = vec![OutlineItem {
        title: "Cover".to_owned(),
        dest: Some(Destination::PageIndex(0)),
        children: vec![
            OutlineItem { title: "Sheet One".to_owned(), dest: Some(Destination::Named("S-1".to_owned())), children: Vec::new() },
            OutlineItem { title: "Sheet Two".to_owned(), dest: Some(Destination::PageIndex(2)), children: Vec::new() },
        ],
    }];
    let doc = author(&pages, &Options { navigation: Navigation { outline, labels }, ..base_options()? })?;

    let read_back = read(&doc)?;
    assert_eq!(read_back.labels.len(), 2);
    assert_eq!(label(&read_back.labels, 0).as_deref(), Some("i"));
    assert_eq!(label(&read_back.labels, 1).as_deref(), Some("S-1"));
    assert_eq!(label(&read_back.labels, 2).as_deref(), Some("S-2"));
    assert_eq!(read_back.outline.len(), 1);
    assert_eq!(read_back.outline[0].title, "Cover");
    assert_eq!(read_back.outline[0].children.len(), 2);
    assert_eq!(read_back.outline[0].children[0].title, "Sheet One");
    assert_eq!(read_back.outline[0].children[1].title, "Sheet Two");
    assert_matches!(read_back.outline[0].dest.as_ref(), Some(Destination::PageIndex(0)));
    match &read_back.outline[0].children[0].dest {
        Some(Destination::Named(name)) => assert_eq!(name, "S-1"),
        Some(Destination::PageIndex(index)) => assert_eq!(*index, 1),
        None => return Err(Failure::Missing(Missing::SheetOneDestination)),
    }
    assert_matches!(read_back.outline[0].children[1].dest.as_ref(), Some(Destination::PageIndex(2)));

    let structure = lopdf::Document::load_mem(doc.data().as_ref())?;
    let page_ids = structure.page_iter().collect::<Vec<_>>();
    let outlines = structure.dereference(structure.catalog()?.get(b"Outlines")?)?.1.as_dict()?;
    let cover = structure.dereference(outlines.get(b"First")?)?.1.as_dict()?;
    let sheet_one = structure.dereference(cover.get(b"First")?)?.1.as_dict()?;
    let sheet_two = structure.dereference(sheet_one.get(b"Next")?)?.1.as_dict()?;
    assert_eq!(cover.get(b"Dest")?.as_array()?[0].as_reference()?, page_ids[0]);
    assert_eq!(sheet_one.get(b"Dest")?.as_str()?, b"S-1");
    assert_eq!(sheet_two.get(b"Dest")?.as_array()?[0].as_reference()?, page_ids[2]);
    let tree = structure.dereference(structure.catalog()?.get(b"Names")?)?.1.as_dict()?;
    let destinations = structure.dereference(tree.get(b"Dests")?)?.1.as_dict()?.get(b"Names")?.as_array()?;
    let (pairs, remainder) = destinations.as_chunks::<2>();
    assert_eq!(remainder, []);
    let named = pairs.iter().map(|pair| Ok::<_, lopdf::Error>((pair[0].as_str()?.to_vec(), pair[1].as_array()?[0].as_reference()?))).collect::<Result<std::collections::BTreeMap<_, _>, _>>()?;
    assert_eq!(named, std::collections::BTreeMap::from([(b"i".to_vec(), page_ids[0]), (b"S-1".to_vec(), page_ids[1]), (b"S-2".to_vec(), page_ids[2])]));

    let three_page_doc = |navigation: Navigation| -> Result<rasm_pdf::Document, Failure> {
        let p0 = simple_page(Size::new(100.0, 100.0), Vec::new())?;
        Ok(author(&[p0.clone(), p0.clone(), p0], &Options { navigation, ..base_options()? })?)
    };

    let zero_start = Navigation { labels: vec![PageLabelRange::new(0).with_style(PageLabelStyle::Decimal).with_start_value(0)], outline: Vec::new() };
    assert_matches!(
        three_page_doc(zero_start),
        Err(Failure::Pdf(PdfError::Refused(errors))) if matches!(errors.first(), (Subject::Page(0), PdfError::Numbering(0)))
    );

    let duplicate_labels = Navigation {
        labels: vec![PageLabelRange::new(0).with_style(PageLabelStyle::None).with_prefix("Dup")],
        outline: vec![OutlineItem { title: "Ambiguous".to_owned(), dest: Some(Destination::Named("Dup".to_owned())), children: Vec::new() }],
    };
    assert_matches!(
        three_page_doc(duplicate_labels),
        Err(Failure::Pdf(PdfError::Refused(errors))) if matches!(errors.first(), (Subject::Outline, PdfError::Named { refusal: Refusal::Label, .. }))
    );

    let missing_dest = Navigation { labels: Vec::new(), outline: vec![OutlineItem { title: "Nowhere".to_owned(), dest: Some(Destination::PageIndex(99)), children: Vec::new() }] };
    assert_matches!(
        three_page_doc(missing_dest),
        Err(Failure::Pdf(PdfError::Refused(errors))) if matches!(errors.first(), (Subject::Outline, PdfError::Named { refusal: Refusal::Destination, .. }))
    );
    Ok(())
}
