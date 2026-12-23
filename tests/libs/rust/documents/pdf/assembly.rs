use core::assert_matches;
use core::panic::Location;
use std::collections::BTreeSet;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use hayro_syntax::object::dict::keys::{ACRO_FORM, ANNOTS, DEST, FIELDS, K, NUMS, PARENT_TREE, PARENT_TREE_NEXT_KEY, STRUCT_PARENTS, STRUCT_TREE_ROOT};
use image_compare::Algorithm;
use kurbo::{Rect, Size};
use lopdf::Object;
use nonempty_collections::{NEVec, nev};
use pdf_writer::types::{AnnotationType, StructRole};
use pdf_writer::writers::{Form, StructTreeRoot};
use pdf_writer::{Finish as _, Name, Pdf, Ref};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_drawing::Visibility;
use rasm_drawing::pages::{Destination, Layer, Link, Page};
use rasm_pdf::authoring::author;
use rasm_pdf::editing::assembly::{Part, assemble, split};
use rasm_pdf::layers::groups;
use rasm_pdf::proofs::compare;
use rasm_pdf::{Document, PdfError, Subject};

use crate::errors::Failure;
use crate::fixtures::{RAW_SIZE, base_options, filled_layer, optional_content, raster, raw_pages, simple_page, text_widget};

// --- [FIXTURES] ------------------------------------------------------------------------

fn colored_doc(colors: impl IntoIterator<Item = [f32; 3]>, layer_name: &str, visibility: Visibility) -> Result<Document, Failure> {
    let name: Arc<str> = Arc::from(layer_name);
    let pages = colors
        .into_iter()
        .map(|rgb| {
            let layer = Layer { print: visibility, view: visibility, ..filled_layer(name.clone(), [(Rect::new(10.0, 10.0, 70.0, 70.0), rgb)])? };
            simple_page(Size::new(100.0, 100.0), vec![layer])
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(author(NEVec::try_from_vec(pages).ok_or(Location::caller())?, base_options()?)?)
}

fn tagged_document(size: [f32; 2], paint: &[u8], layer: Option<&str>, field: &str, kids: impl FnOnce(&mut StructTreeRoot<'_>, Ref)) -> Result<Document, Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let widget = ids.bump();
    let group = layer.map(|label| optional_content(&mut pdf, &mut ids, [(label, Visibility::Visible)]));
    let content = [b"/P << /MCID 0 >> BDC\n".as_slice(), paint, b"\nEMC"].concat();
    let (tree, [page]) = raw_pages(&mut pdf, &mut ids, size, [&content], |_, page| {
        page.annotations([widget]).struct_parents(0);
        group.iter().for_each(|&(_, [id])| {
            page.resources().insert(Name(b"Properties")).dict().pair(Name(b"Layer"), id);
        });
    })?;

    let [root, child, parents, form] = core::array::from_fn(|_| ids.bump());
    let mut element = pdf.struct_element(child);
    element.kind(StructRole::P).parent(root).page(page).pair(Name(K), 0);
    element.finish();
    let mut tree_root = pdf.indirect(root).start::<StructTreeRoot<'_>>();
    kids(&mut tree_root, child);
    tree_root.pair(Name(PARENT_TREE), parents);
    tree_root.parent_tree_next_key(1);
    tree_root.finish();
    let mut parent_dict = pdf.indirect(parents).dict();
    let mut numbers = parent_dict.insert(Name(NUMS)).array();
    numbers.item(0).push().array().item(child);
    numbers.finish();
    parent_dict.finish();

    text_widget(&mut pdf, widget, page, field, "initial", pdf_writer::Rect::new(10.0, 10.0, 80.0, 30.0));
    pdf.indirect(form).start::<Form<'_>>().fields([widget]).pair(Name(b"NeedAppearances"), true);

    let mut catalog = pdf.catalog(ids.bump());
    catalog.pages(tree).pair(Name(STRUCT_TREE_ROOT), root).pair(Name(ACRO_FORM), form);
    group.iter().for_each(|(properties, _)| {
        catalog.pair(Name(b"OCProperties"), *properties);
    });
    catalog.finish();
    Ok(Document::new(pdf.finish(), None)?)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [ASSEMBLY]

#[test]
fn assemble_duplicates_page_stripping_annots_and_struct_parents_and_merges_layers() -> Result<(), Failure> {
    let doc_a = tagged_document([100.0; 2], b"/OC /Layer BDC 0.9 0.1 0.1 rg 10 30 60 60 re f EMC", Some("LayerA"), "FieldA", |root, child| {
        root.child(child);
    })?;
    let doc_b = colored_doc([[0.1, 0.1, 0.9]], "LayerB", Visibility::Hidden)?;

    let merged = assemble(nev![Part { document: doc_a, pages: Some(nev![0, 0]) }, Part { document: doc_b, pages: None },], "rasm-test")?;
    assert_eq!(merged.page_count(), 3);

    let structure = lopdf::Document::load_mem(merged.bytes())?;
    let sheets = structure.page_iter().collect::<Vec<_>>();
    assert_eq!(sheets.len(), 3);
    let original = structure.get_dictionary(sheets[0])?;
    assert_eq!(original.get(ANNOTS)?.as_array()?.len(), 1);
    assert_eq!(original.get(STRUCT_PARENTS)?.as_i64()?, 0);
    assert!(!structure.get_dictionary(sheets[1])?.has(ANNOTS), "duplicate page strips /Annots");
    assert!(!structure.get_dictionary(sheets[1])?.has(STRUCT_PARENTS), "duplicate page strips /StructParents");

    let raster = raster(36.0)?;
    let sim = compare([(&merged, 0), (&merged, 1)], &raster, &Algorithm::MSSIMSimple)?;
    assert_abs_diff_eq!(sim.score, 1.0, epsilon = 1.0e-6);

    let merged_groups = groups(&merged)?;
    let names = merged_groups.iter().map(|(_, group)| (group.name.as_ref(), group.view == Visibility::Visible, group.print == Visibility::Visible)).collect::<BTreeSet<_>>();
    assert_eq!(names, BTreeSet::from([("LayerA", true, true), ("LayerB", false, false)]));
    Ok(())
}

#[test]
fn assemble_resolves_legacy_named_link_to_selected_page() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [link, destinations] = core::array::from_fn(|_| ids.bump());
    let (tree, [_, target]) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b"", b""], |index, page| {
        [Some(link), None][index].iter().copied().for_each(|link| {
            page.annotations([link]);
        });
    })?;
    let home = Name(b"Home");
    pdf.destinations(destinations).insert(home).page(target).fit();
    pdf.annotation(link).subtype(AnnotationType::Link).rect(pdf_writer::Rect::new(0.0, 0.0, 20.0, 20.0)).pair(Name(DEST), home);
    pdf.catalog(ids.bump()).pages(tree).destinations(destinations);
    let with_named = Document::new(pdf.finish(), None)?;
    let reassembled = assemble(nev![Part { document: with_named, pages: Some(nev![1, 0]) }], "rasm-test")?;
    let check = reassembled.structure()?;
    let reordered = check.page_iter().collect::<Vec<_>>();
    let [destination, source] = reordered.as_array::<2>().ok_or(Location::caller())?;
    let check_annots = check.get_page_annotations(*source)?;
    let [rewritten] = check_annots.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(rewritten.get(DEST)?.as_array()?, &[Object::Reference(*destination), Object::from("Fit")]);
    Ok(())
}

#[test]
fn assemble_shifts_struct_tree_parent_keys_and_merges_acroform_fields() -> Result<(), Failure> {
    let doc_a = tagged_document(RAW_SIZE, b"BT /F1 12 Tf 20 80 Td (alpha) Tj ET", None, "AlphaField", |root, child| {
        root.child(child);
    })?;
    let doc_b = tagged_document(RAW_SIZE, b"BT /F1 12 Tf 20 80 Td (beta) Tj ET", None, "BetaField", |root, child| {
        root.children().item(child);
    })?;

    let merged = assemble(nev![Part { document: doc_a, pages: None }, Part { document: doc_b, pages: None }], "rasm-test")?;
    let structure = lopdf::Document::load_mem(merged.bytes())?;
    let catalog = structure.catalog()?;
    let pages = structure.page_iter().collect::<Vec<_>>();

    let form = catalog.get_deref(ACRO_FORM, &structure)?.as_dict()?;
    let fields = form.get(FIELDS)?.as_array()?;
    let field_and_page = fields
        .iter()
        .map(|field| {
            let held = structure.dereference(field)?.1.as_dict()?;
            Ok::<_, lopdf::Error>((lopdf::decode_text_string(held.get(b"T")?)?, held.get(b"P")?.as_reference()?))
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(field_and_page, [("AlphaField".to_owned(), pages[0]), ("BetaField".to_owned(), pages[1])]);

    let (root, struct_root) = structure.dereference(catalog.get(STRUCT_TREE_ROOT)?)?;
    let struct_root = struct_root.as_dict()?;
    let kids = struct_root.get(K)?.as_array()?;
    let children = kids.iter().map(Object::as_reference).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(children.len(), pages.len(), "both singleton and array children must survive assembly");
    let parent_tree = struct_root.get_deref(PARENT_TREE, &structure)?.as_dict()?;
    let nums = parent_tree.get(NUMS)?.as_array()?;
    let page_keys = pages.iter().map(|&page| structure.get_dictionary(page)?.get(STRUCT_PARENTS)?.as_i64()).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(page_keys, [0, 1]);
    assert_eq!(nums, &[Object::Integer(0), Object::Array(vec![children[0].into()]), Object::Integer(1), Object::Array(vec![children[1].into()])]);
    let parents = children
        .iter()
        .map(|&child| {
            let elem = structure.get_dictionary(child)?;
            Ok::<_, lopdf::Error>((elem.get(b"P")?.as_reference()?, elem.get(b"Pg")?.as_reference()?, elem.get(K)?.as_array()?[0].as_i64()?))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let root = root.ok_or(Location::caller())?;
    assert_eq!(parents, [(root, pages[0], 0), (root, pages[1], 0)]);
    assert_eq!(struct_root.get(PARENT_TREE_NEXT_KEY)?.as_i64()?, 2);

    let split_first = split(&merged, [nev![1]], "rasm-test")?;
    let [first] = split_first.as_array::<1>().ok_or(Location::caller())?;
    let first_struct = first.structure()?;
    let first_form = first_struct.catalog()?.get_deref(ACRO_FORM, first_struct)?.as_dict()?;
    let first_fields = first_form.get(FIELDS)?.as_array()?;
    let [field] = first_fields.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(lopdf::decode_text_string(first_struct.dereference(field)?.1.as_dict()?.get(b"T")?)?, "BetaField");
    Ok(())
}

// --- [PAGE_SELECTION]

#[test]
fn split_drops_links_targeting_excluded_pages_and_keeps_internal_links() -> Result<(), Failure> {
    let page_0 = Page {
        links: vec![Link { area: Rect::new(10.0, 10.0, 40.0, 40.0), destination: Destination::Page { index: 1, area: None } }],
        ..simple_page(Size::new(100.0, 100.0), vec![filled_layer("L".into(), [(Rect::new(10.0, 10.0, 40.0, 40.0), [0.2, 0.5, 0.8])])?])?
    };
    let page_1 = simple_page(Size::new(100.0, 100.0), vec![filled_layer("L".into(), [(Rect::new(50.0, 50.0, 90.0, 90.0), [0.8, 0.2, 0.2])])?])?;
    let source = author(&[page_0, page_1], base_options()?)?;

    let parts = split(&source, [nev![0], nev![1, 0]], "rasm-test")?;
    assert_eq!(parts.len(), 2);

    let [first, both] = parts.as_array::<2>().ok_or(Location::caller())?;

    let first_only = first.structure()?;
    let p0_only = first_only.page_iter().next().ok_or(Location::caller())?;
    assert_matches!(first_only.get_page_annotations(p0_only)?.as_slice(), [], "link to excluded page 1");

    let both = both.structure()?;
    let pages = both.page_iter().collect::<Vec<_>>();
    let [target, p0_both] = pages.as_array::<2>().ok_or(Location::caller())?;
    let retained_both = both.get_page_annotations(*p0_both)?;
    let [link_dict] = retained_both.as_array::<1>().ok_or(Location::caller())?;
    let destination = match link_dict.get(DEST) {
        Err(lopdf::Error::DictKey(_)) => link_dict.get_deref(b"A", both)?.as_dict()?.get(b"D"),
        result => result,
    }?;
    let explicit = both.dereference(destination)?.1.as_array()?;
    assert_eq!(explicit[0].as_reference()?, *target, "link must target original page 1 now at position 0");
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(8))]
fn split_of_assemble_round_trips_page_counts_and_renders_identically(
    #[strategy = 1..=3_usize] left_pages: usize,
    #[strategy = 1..=3_usize] right_count: usize,
) -> proptest::test_runner::TestCaseResult {
    let intensities = [0.2, 0.4, 0.6];
    let left_doc = colored_doc(intensities.into_iter().take(left_pages).map(|red| [red, 0.1, 0.8]), "Left", Visibility::Visible)?;
    let right_doc = colored_doc(intensities.into_iter().take(right_count).map(|blue| [0.1, 0.8, blue]), "Right", Visibility::Visible)?;

    let merged = assemble(nev![Part { document: left_doc.clone(), pages: None }, Part { document: right_doc.clone(), pages: None }], "rasm-test")?;
    prop_assert_eq!(merged.page_count(), left_pages + right_count);

    let left_sel = NEVec::try_from_vec((0..left_pages).collect()).ok_or_else(|| TestCaseError::fail("empty left"))?;
    let right_sel = NEVec::try_from_vec((left_pages..(left_pages + right_count)).collect()).ok_or_else(|| TestCaseError::fail("empty right"))?;
    let pieces = split(&merged, [left_sel, right_sel], "rasm-test")?;
    prop_assert_eq!(pieces[0].page_count(), left_pages);
    prop_assert_eq!(pieces[1].page_count(), right_count);

    let raster = raster(36.0)?;
    let scores = [(&left_doc, &pieces[0], left_pages), (&right_doc, &pieces[1], right_count)]
        .into_iter()
        .flat_map(|(original, part, count)| (0..count).map(move |index| (original, part, index)))
        .map(|(original, part, index)| compare([(original, index), (part, index)], &raster, &Algorithm::MSSIMSimple).map(|score| score.score))
        .collect::<Result<Vec<_>, _>>()?;
    prop_assert!(scores.iter().all(|&score| score > 0.999), "all corresponding page scores: {:?}", scores);
    Ok(())
}

#[test]
fn assemble_and_split_refuse_out_of_bounds_page_indices() -> Result<(), Failure> {
    let doc = colored_doc([[0.4, 0.4, 0.4]], "L", Visibility::Visible)?;
    assert_matches!(
        assemble(nev![Part { document: doc.clone(), pages: Some(nev![2]) }], "rasm-test"),
        Err(PdfError::Refused(errors)) if matches!(errors.first(), (Subject::Part(0), PdfError::Refused(inner)) if matches!(inner.first(), (Subject::Page(2), PdfError::Page { index: 2, count: 1 })))
    );
    assert_matches!(
        split(&doc, [nev![5]], "rasm-test"),
        Err(PdfError::Refused(errors)) if matches!(errors.first(), (Subject::Part(0), PdfError::Refused(inner)) if matches!(inner.first(), (Subject::Page(5), PdfError::Page { index: 5, count: 1 })))
    );

    Ok(())
}
