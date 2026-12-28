use core::assert_matches;
use core::panic::Location;

use kurbo::{Rect, Size};
use pdf_oxide::extractors::{PageLabelRange, PageLabelStyle};
use pdf_oxide::Destination;
use pdf_oxide::writer::{FitMode, OutlineDestination, OutlineItem, OutlineStyle};
use rasm_pdf::authoring::{Options, author};
use rasm_pdf::navigation::{Navigation, label, read};
use rasm_pdf::{Document, PdfError, Refusal, Subject};
use rstest::rstest;

use crate::errors::Failure;
use crate::fixtures::{base_options, filled_layer, raw_pdf, simple_page};

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::alpha_upper_first(PageLabelStyle::AlphaUpper, 1, None, 0, Some("A"))]
#[case::alpha_upper_z(PageLabelStyle::AlphaUpper, 26, None, 0, Some("Z"))]
#[case::alpha_upper_aa(PageLabelStyle::AlphaUpper, 27, None, 0, Some("AA"))]
#[case::alpha_upper_bb(PageLabelStyle::AlphaUpper, 28, None, 0, Some("BB"))]
#[case::alpha_upper_aaa(PageLabelStyle::AlphaUpper, 53, None, 0, Some("AAA"))]
#[case::alpha_lower_aa(PageLabelStyle::AlphaLower, 27, None, 0, Some("aa"))]
#[case::none_prefix_only(PageLabelStyle::None, 1, Some("Cover"), 0, Some("Cover"))]
#[case::none_ignores_unused_numbering(PageLabelStyle::None, u64::MAX, Some("Cover"), 1, Some("Cover"))]
#[case::alpha_zero_is_invalid(PageLabelStyle::AlphaUpper, 0, None, 0, None)]
#[case::decimal_overflow(PageLabelStyle::Decimal, u64::MAX, None, 1, None)]
fn label_formats_iso_styles_and_repeated_letter_tables(#[case] style: PageLabelStyle, #[case] start: u64, #[case] prefix: Option<&str>, #[case] page: usize, #[case] want: Option<&str>) {
    let range = PageLabelRange { prefix: prefix.map(str::to_owned), ..PageLabelRange::new(0).with_style(style).with_start_value(start) };
    assert_eq!(label(&[range], page).as_deref(), want);
}

#[test]
fn label_returns_none_for_empty_ranges_and_falls_back_before_first_range() {
    assert_eq!(label(&[], 0), None);
    let ranges = [PageLabelRange::new(2).with_style(PageLabelStyle::AlphaUpper).with_start_value(1)];
    assert_eq!([0, 1, 2, 3].map(|page| label(&ranges, page)).each_ref().map(Option::as_deref), [Some("1"), Some("2"), Some("A"), Some("B")]);
}

#[test]
fn unicode_page_label_and_bookmark_share_a_pdf_text_string_key() -> Result<(), Failure> {
    let page = simple_page(Size::new(100.0, 100.0), vec![])?;
    let name = "図-1";
    let navigation = Navigation {
        labels: vec![PageLabelRange::new(0).with_prefix("図-")],
        outline: vec![OutlineItem::with_destination("Drawing", OutlineDestination::Named(name.to_owned()))],
    };
    let document = author([&page], &Options { navigation, ..base_options()?.clone() })?;
    let structure = document.structure()?;
    let catalog = structure.catalog()?;
    let outline = catalog.get_deref(b"Outlines", structure)?.as_dict()?.get_deref(b"First", structure)?.as_dict()?;
    let names = catalog.get_deref(b"Names", structure)?.as_dict()?.get_deref(b"Dests", structure)?.as_dict()?.get_deref(b"Names", structure)?.as_array()?;
    let [key, target] = names.as_array::<2>().ok_or(Location::caller())?;
    let destination = outline.get_deref(b"Dest", structure)?;
    assert_eq!(lopdf::decode_text_string(destination)?, name);
    assert_eq!(destination.as_str()?, key.as_str()?);
    assert_eq!(target.as_array()?.first().and_then(|page| page.as_reference().ok()), structure.page_iter().next());
    Ok(())
}

#[test]
fn navigation_reports_a_cycle_in_the_page_labels_tree() -> Result<(), Failure> {
    let original = raw_pdf([b""])?;
    let mut structure = original.structure()?.clone();
    let tree = structure.try_new_object_id()?;
    structure.set_object(tree, lopdf::dictionary! { "Kids" => vec![lopdf::Object::Reference(tree)] });
    structure.catalog_mut()?.set(b"PageLabels", tree);
    let mut bytes = Vec::new();
    structure.save_to(&mut bytes)?;
    let document = Document::new(bytes, None)?;
    assert_matches!(read(&document), Err(PdfError::Structure(lopdf::Error::ReferenceCycle(id))) if id == tree);
    Ok(())
}

#[test]
fn navigation_round_trips_outline_hierarchy_and_labels_and_enforces_refusals() -> Result<(), Failure> {
    let pages = [[0.1, 0.2, 0.3], [0.3, 0.2, 0.1], [0.2, 0.3, 0.1]].try_map(|rgb| simple_page(Size::new(100.0, 100.0), vec![filled_layer("L".into(), [(Rect::new(10.0, 10.0, 40.0, 40.0), rgb)])?]))?;
    let labels =
        vec![PageLabelRange::new(0).with_style(PageLabelStyle::RomanLower).with_start_value(1), PageLabelRange::new(1).with_style(PageLabelStyle::Decimal).with_prefix("S-").with_start_value(1)];
    let mut cover = OutlineItem::with_destination("Cover", OutlineDestination::PageFit { page: 0, fit: FitMode::FitH(Some(40.0)) })
        .with_open(false)
        .with_style(OutlineStyle::new().bold().color(0.0, 0.5, 1.0));
    cover.add_child(OutlineItem::with_destination("Sheet One", OutlineDestination::Named("S-1".to_owned())));
    cover.add_child(OutlineItem::new("Sheet Two", 2));
    let outline = vec![cover];
    let doc = author(&pages, &Options { navigation: Navigation { outline, labels }, ..base_options()?.clone() })?;

    let read_back = read(&doc)?;
    assert_eq!(read_back.labels.len(), 2);
    assert_eq!([0, 1, 2].map(|page| label(&read_back.labels, page)).each_ref().map(Option::as_deref), [Some("i"), Some("S-1"), Some("S-2")]);
    let [cover] = read_back.outline.as_array::<1>().ok_or(Location::caller())?;
    let [sheet_one, sheet_two] = cover.children.as_array::<2>().ok_or(Location::caller())?;
    assert_eq!(cover.count, Some(-2));
    assert!(cover.bold);
    assert_eq!(cover.color, Some([0.0, 0.5, 1.0]));
    let view = cover.view.as_ref().ok_or(Location::caller())?;
    assert_eq!((view.fit_type.as_str(), view.params.as_slice()), ("FitH", &[Some(40.0)][..]));
    assert_eq!([cover, sheet_one, sheet_two].map(|item| item.title.as_str()), ["Cover", "Sheet One", "Sheet Two"]);
    assert_matches!(
        [cover, sheet_one, sheet_two].map(|item| item.dest.as_ref()),
        [Some(Destination::PageIndex(0)), middle, Some(Destination::PageIndex(2))]
            if matches!(middle, Some(Destination::PageIndex(1))) || matches!(middle, Some(Destination::Named(name)) if name == "S-1")
    );

    let structure = lopdf::Document::load_mem(doc.bytes())?;
    let page_ids = structure.page_iter().collect::<Vec<_>>();
    let catalog = structure.catalog()?;
    let outlines = catalog.get_deref(b"Outlines", &structure)?.as_dict()?;
    let root_entry = outlines.get_deref(b"First", &structure)?.as_dict()?;
    let first_entry = root_entry.get_deref(b"First", &structure)?.as_dict()?;
    let second_entry = first_entry.get_deref(b"Next", &structure)?.as_dict()?;
    assert_eq!(root_entry.get(b"Dest")?.as_array()?[0].as_reference()?, page_ids[0]);
    assert_eq!(first_entry.get(b"Dest")?.as_str()?, b"S-1");
    assert_eq!(second_entry.get(b"Dest")?.as_array()?[0].as_reference()?, page_ids[2]);
    let tree = catalog.get_deref(b"Names", &structure)?.as_dict()?;
    let destinations = tree.get_deref(b"Dests", &structure)?.as_dict()?.get(b"Names")?.as_array()?;
    let (pairs, remainder) = destinations.as_chunks::<2>();
    assert_eq!(remainder, []);
    let named = pairs.iter().map(|pair| Ok::<_, lopdf::Error>((pair[0].as_str()?, pair[1].as_array()?[0].as_reference()?))).collect::<Result<std::collections::BTreeMap<_, _>, _>>()?;
    assert_eq!(named, std::collections::BTreeMap::from([(b"i".as_slice(), page_ids[0]), (b"S-1".as_slice(), page_ids[1]), (b"S-2".as_slice(), page_ids[2])]));

    let empty = simple_page(Size::new(100.0, 100.0), vec![])?;
    let empty_pages = [&empty; 3];
    let options = base_options()?;
    let three_page_doc = |navigation: Navigation| author(empty_pages, &Options { navigation, ..options.clone() });

    let zero_start = Navigation { labels: vec![PageLabelRange::new(0).with_style(PageLabelStyle::Decimal).with_start_value(0)], outline: Vec::new() };
    assert_matches!(
        three_page_doc(zero_start),
        Err(PdfError::Refused(errors)) if matches!(errors.first(), (Subject::Page(0), PdfError::Numbering(0)))
    );

    let duplicate_labels = Navigation {
        labels: vec![PageLabelRange::new(0).with_style(PageLabelStyle::None).with_prefix("Dup")],
        outline: vec![OutlineItem::with_destination("Ambiguous", OutlineDestination::Named("Dup".to_owned()))],
    };
    assert_matches!(
        three_page_doc(duplicate_labels),
        Err(PdfError::Refused(errors)) if matches!(errors.first(), (Subject::Outline, PdfError::Named { refusal: Refusal::Label, .. }))
    );

    let missing_dest = Navigation { labels: Vec::new(), outline: vec![OutlineItem::new("Nowhere", 99)] };
    assert_matches!(
        three_page_doc(missing_dest),
        Err(PdfError::Refused(errors)) if matches!(errors.first(), (Subject::Outline, PdfError::Named { refusal: Refusal::Destination, .. }))
    );
    Ok(())
}
