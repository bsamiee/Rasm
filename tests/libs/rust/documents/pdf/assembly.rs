use core::assert_matches;
use core::panic::Location;
use std::collections::BTreeSet;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use hayro_syntax::object::dict::keys::{ACRO_FORM, ANNOTS, DEST, FIELDS, K, NUMS, PARENT_TREE, PARENT_TREE_NEXT_KEY, STRUCT_PARENTS, STRUCT_TREE_ROOT};
use image_compare::Algorithm;
use kurbo::{Rect, Size};
use lopdf::{Dictionary, Object, ObjectId, dictionary};
use nonempty_collections::{NEVec, nev};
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
use crate::fixtures::{base_options, raster, raw_pages, rect_fill, serialize, simple_page, text_widget};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn page_annots(document: &lopdf::Document, page: ObjectId) -> Result<&[Object], Failure> {
    match document.get_dictionary(page)?.get_deref(ANNOTS, document) {
        Ok(object) => Ok(object.as_array()?),
        Err(lopdf::Error::DictKey(_)) => Ok(&[]),
        Err(error) => Err(error.into()),
    }
}

fn colored_doc(colors: impl IntoIterator<Item = [f32; 3]>, layer_name: &str, visibility: Visibility) -> Result<Document, Failure> {
    let name: Arc<str> = Arc::from(layer_name);
    let pages = colors
        .into_iter()
        .map(|rgb| {
            let layer = Layer { name: name.clone(), print: visibility, view: visibility, elements: vec![rect_fill(Rect::new(10.0, 10.0, 70.0, 70.0), rgb)?] };
            simple_page(Size::new(100.0, 100.0), vec![layer])
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(author(NEVec::try_from_vec(pages).ok_or(Location::caller())?, &base_options()?)?)
}

fn tag_with_widget(mut pdf: lopdf::Document, page: ObjectId, kids: impl FnOnce(ObjectId) -> Object, name: &str) -> Result<Document, Failure> {
    let content = pdf.get_page_content(page);
    pdf.change_page_content(page, [b"/P << /MCID 0 >> BDC\n".as_slice(), &content, b"\nEMC"].concat())?;
    let root = pdf.try_new_object_id()?;
    let child = pdf.try_add_object(dictionary! { "Type" => "StructElem", "S" => "P", "P" => root, "Pg" => page, "K" => 0 })?;
    let parents = pdf.try_add_object(dictionary! { "Nums" => vec![Object::Integer(0), Object::Array(vec![child.into()])] })?;
    pdf.set_object(root, dictionary! { "Type" => "StructTreeRoot", "K" => kids(child), "ParentTree" => parents, "ParentTreeNextKey" => 1 });
    pdf.get_dictionary_mut(page)?.set(STRUCT_PARENTS, 0);
    let form = text_widget(&mut pdf, page, name, "initial", [10, 10, 80, 30])?;
    let form = pdf.try_add_object(form)?;
    let catalog = pdf.catalog_mut()?;
    catalog.set(STRUCT_TREE_ROOT, root);
    catalog.set(ACRO_FORM, form);
    serialize(pdf)
}

#[test]
fn assemble_duplicates_page_stripping_annots_and_struct_parents_and_merges_layers() -> Result<(), Failure> {
    let doc_a = colored_doc([[0.9, 0.1, 0.1]], "LayerA", Visibility::Visible)?;
    let doc_b = colored_doc([[0.1, 0.1, 0.9]], "LayerB", Visibility::Hidden)?;
    let source = lopdf::Document::load_mem(doc_a.bytes())?;
    let page = source.page_iter().next().ok_or(Location::caller())?;
    let with_widget = tag_with_widget(source, page, Object::Reference, "FieldA")?;

    let merged = assemble(nev![Part { document: with_widget, pages: Some(nev![0, 0]) }, Part { document: doc_b, pages: None },], "rasm-test")?;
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
fn split_drops_links_targeting_excluded_pages_and_keeps_internal_links() -> Result<(), Failure> {
    let page_0 = Page {
        links: vec![Link { area: Rect::new(10.0, 10.0, 40.0, 40.0), destination: Destination::Page { index: 1, area: None } }],
        ..simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("L"), elements: vec![rect_fill(Rect::new(10.0, 10.0, 40.0, 40.0), [0.2, 0.5, 0.8])?], .. }])?
    };
    let page_1 = simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("L"), elements: vec![rect_fill(Rect::new(50.0, 50.0, 90.0, 90.0), [0.8, 0.2, 0.2])?], .. }])?;
    let source = author(&[page_0, page_1], &base_options()?)?;

    let parts = split(&source, [nev![0], nev![1, 0]], "rasm-test")?;
    assert_eq!(parts.len(), 2);

    let first_only = lopdf::Document::load_mem(parts[0].bytes())?;
    let p0_only = first_only.page_iter().next().ok_or(Location::caller())?;
    let retained_only = page_annots(&first_only, p0_only)?;
    assert!(retained_only.is_empty(), "link to excluded page 1 must be dropped");

    let both = lopdf::Document::load_mem(parts[1].bytes())?;
    let pages = both.page_iter().collect::<Vec<_>>();
    let [target, p0_both] = pages.as_array::<2>().ok_or(Location::caller())?;
    let retained_both = page_annots(&both, *p0_both)?;
    assert_eq!(retained_both.len(), 1, "link to included page 1 must be kept");
    let link_dict = both.dereference(&retained_both[0])?.1.as_dict()?;
    let destination = match link_dict.get(DEST) {
        Ok(value) => value,
        Err(_) => both.dereference(link_dict.get(b"A")?)?.1.as_dict()?.get(b"D")?,
    };
    let explicit = both.dereference(destination)?.1.as_array()?;
    assert_eq!(explicit[0].as_reference()?, *target, "link must target original page 1 now at position 0");
    Ok(())
}

#[test]
fn assemble_shifts_struct_tree_parent_keys_and_merges_acroform_fields() -> Result<(), Failure> {
    let (alpha, [alpha_page]) = raw_pages([b"BT /F1 12 Tf 20 80 Td (alpha) Tj ET"])?;
    let (beta, [beta_page]) = raw_pages([b"BT /F1 12 Tf 20 80 Td (beta) Tj ET"])?;
    let doc_a = tag_with_widget(alpha, alpha_page, Object::Reference, "AlphaField")?;
    let doc_b = tag_with_widget(beta, beta_page, |child| Object::Array(vec![child.into()]), "BetaField")?;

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
    let first_struct = lopdf::Document::load_mem(split_first[0].bytes())?;
    let first_form = first_struct.catalog()?.get_deref(ACRO_FORM, &first_struct)?.as_dict()?;
    let first_fields = first_form.get(FIELDS)?.as_array()?;
    let [field] = first_fields.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(lopdf::decode_text_string(first_struct.dereference(field)?.1.as_dict()?.get(b"T")?)?, "BetaField");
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

#[test]
fn assemble_resolves_legacy_named_link_to_selected_page() -> Result<(), Failure> {
    let (mut named_doc, [page, target]) = raw_pages([b"", b""])?;
    let dest = Object::Array(vec![Object::Reference(target), Object::from("Fit")]);
    named_doc.catalog_mut()?.set(b"Dests", Dictionary::from_iter([(b"Home".to_vec(), dest)]));
    let link = named_doc.try_add_object(dictionary! {
        "Type" => "Annot",
        "Subtype" => "Link",
        "Rect" => [0, 0, 20, 20].map(Object::from).to_vec(),
        "Dest" => Object::from("Home"),
    })?;
    named_doc.get_dictionary_mut(page)?.set(ANNOTS, vec![Object::Reference(link)]);
    let with_named = serialize(named_doc)?;
    let reassembled = assemble(nev![Part { document: with_named, pages: Some(nev![1, 0]) }], "rasm-test")?;
    let check = lopdf::Document::load_mem(reassembled.bytes())?;
    let reordered = check.page_iter().collect::<Vec<_>>();
    let [destination, source] = reordered.as_array::<2>().ok_or(Location::caller())?;
    let check_annots = check.get_dictionary(*source)?.get(ANNOTS)?.as_array()?;
    let rewritten = check.dereference(&check_annots[0])?.1.as_dict()?;
    assert_eq!(rewritten.get(DEST)?.as_array()?, &[Object::Reference(*destination), Object::from("Fit")]);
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
