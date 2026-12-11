use core::assert_matches;
use std::collections::BTreeSet;
use std::sync::Arc;

use approx::assert_abs_diff_eq;
use hayro_syntax::object::dict::keys::{ACRO_FORM, ANNOTS, DEST, FIELDS, K, NUMS, PARENT_TREE, PARENT_TREE_NEXT_KEY, STRUCT_PARENTS, STRUCT_TREE_ROOT};
use image_compare::Algorithm;
use kurbo::{Rect, Size};
use lopdf::{Dictionary, Object, dictionary, text_string};
use nonempty_collections::{NEVec, nev};
use proptest::prelude::*;
use proptest::property_test;
use rasm_drawing::Visibility;
use rasm_drawing::pages::{Destination, Layer, Link, Page};
use rasm_pdf::{Document, Part, PdfError, Raster, Subject, assemble, author, compare, groups, split};
use uom::si::f64::LinearNumberDensity;
use uom::si::linear_number_density::per_inch;

use super::extraction::raw_pdf;
use crate::{Failure, Missing, base_options, point_unit, rect_fill, simple_page};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn page_annots(document: &lopdf::Document, page: lopdf::ObjectId) -> Result<Vec<Object>, Failure> {
    match document.get_dictionary(page)?.get(ANNOTS) {
        Ok(object) => Ok(object.as_array()?.clone()),
        Err(lopdf::Error::DictKey(_)) => Ok(Vec::new()),
        Err(error) => Err(error.into()),
    }
}

fn low_dpi_raster() -> Result<Raster, Failure> {
    let resolution = rasm_drawing::Resolution::try_new(LinearNumberDensity::new::<per_inch>(36.0))?;
    Ok(Raster { resolution, .. })
}

fn colored_doc(colors: &[[f32; 3]], layer_name: &str, visibility: Visibility) -> Result<Document, Failure> {
    let pages = colors
        .iter()
        .map(|&rgb| {
            let layer = Layer { name: Arc::from(layer_name), print: visibility, view: visibility, elements: vec![rect_fill(Rect::new(10.0, 10.0, 70.0, 70.0), rgb)?] };
            simple_page(Size::new(100.0, 100.0), vec![layer])
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(author(NEVec::try_from_vec(pages).ok_or(Failure::Missing(Missing::NonemptyPages))?, &base_options()?)?)
}

fn add_widget_field(document: &Document, field_name: &str) -> Result<Document, Failure> {
    let mut structure = lopdf::Document::load_mem(document.data().as_ref())?;
    let page = structure.page_iter().next().ok_or(Failure::Missing(Missing::Page))?;
    let widget = structure.try_add_object(dictionary! {
        "Type" => "Annot",
        "Subtype" => "Widget",
        "FT" => "Tx",
        "T" => text_string(field_name),
        "V" => text_string("initial"),
        "Rect" => vec![Object::from(10), Object::from(10), Object::from(80), Object::from(30)],
        "P" => page,
    })?;
    let mut annots = page_annots(&structure, page)?;
    annots.push(Object::Reference(widget));
    structure.get_dictionary_mut(page)?.set(ANNOTS, annots);
    let form = structure.try_add_object(dictionary! {
        "Fields" => vec![Object::Reference(widget)],
        "NeedAppearances" => true,
    })?;
    structure.catalog_mut()?.set(ACRO_FORM, form);
    let mut bytes = Vec::new();
    structure.save_to(&mut bytes)?;
    Ok(Document::new(bytes, None)?)
}

#[test]
fn assemble_duplicates_page_stripping_annots_and_struct_parents_and_merges_layers() -> Result<(), Failure> {
    let doc_a = colored_doc(&[[0.9, 0.1, 0.1]], "LayerA", Visibility::Visible)?;
    let doc_b = colored_doc(&[[0.1, 0.1, 0.9]], "LayerB", Visibility::Hidden)?;
    let with_widget = add_widget_field(&tagged(&doc_a)?, "FieldA")?;

    let merged = assemble(nev![Part { document: with_widget, pages: Some(nev![0, 0]) }, Part { document: doc_b, pages: None },], "rasm-test")?;
    assert_eq!(merged.pages().len(), 3);

    let structure = lopdf::Document::load_mem(merged.data().as_ref())?;
    let sheets = structure.page_iter().collect::<Vec<_>>();
    assert_eq!(sheets.len(), 3);
    let original = structure.get_dictionary(sheets[0])?;
    assert_eq!(original.get(ANNOTS)?.as_array()?.len(), 1);
    assert_eq!(original.get(STRUCT_PARENTS)?.as_i64()?, 0);
    assert!(!structure.get_dictionary(sheets[1])?.has(ANNOTS), "duplicate page strips /Annots");
    assert!(!structure.get_dictionary(sheets[1])?.has(STRUCT_PARENTS), "duplicate page strips /StructParents");

    let raster = low_dpi_raster()?;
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
        size: Size::new(100.0, 100.0),
        unit: point_unit()?,
        layers: vec![Layer { name: Arc::from("L"), elements: vec![rect_fill(Rect::new(10.0, 10.0, 40.0, 40.0), [0.2, 0.5, 0.8])?], .. }],
        links: vec![Link { area: Rect::new(10.0, 10.0, 40.0, 40.0), destination: Destination::Page { index: 1, area: None } }],
        ..
    };
    let page_1 = simple_page(Size::new(100.0, 100.0), vec![Layer { name: Arc::from("L"), elements: vec![rect_fill(Rect::new(50.0, 50.0, 90.0, 90.0), [0.8, 0.2, 0.2])?], .. }])?;
    let source = author(&[page_0, page_1], &base_options()?)?;

    let parts = split(&source, [nev![0], nev![1, 0]], "rasm-test")?;
    assert_eq!(parts.len(), 2);

    let first_only = lopdf::Document::load_mem(parts[0].data().as_ref())?;
    let p0_only = first_only.page_iter().next().ok_or(Failure::Missing(Missing::FirstPage))?;
    let retained_only = page_annots(&first_only, p0_only)?;
    assert_eq!(retained_only.len(), 0, "link to excluded page 1 must be dropped");

    let both = lopdf::Document::load_mem(parts[1].data().as_ref())?;
    let pages = both.page_iter().collect::<Vec<_>>();
    let [target, p0_both] = &pages else {
        return Err(Failure::Missing(Missing::TwoReorderedPages));
    };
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

fn tagged(document: &Document) -> Result<Document, Failure> {
    let mut structure = lopdf::Document::load_mem(document.data().as_ref())?;
    let page = structure.page_iter().next().ok_or(Failure::Missing(Missing::Page))?;
    let content = structure.get_page_content(page);
    let marked = [b"/P << /MCID 0 >> BDC\n".as_slice(), &content, b"\nEMC"].concat();
    structure.change_page_content(page, marked)?;
    let root = structure.try_new_object_id()?;
    let child = structure.try_add_object(dictionary! { "Type" => "StructElem", "S" => "P", "P" => root, "Pg" => page, "K" => 0 })?;
    let parents = structure.try_add_object(dictionary! { "Nums" => vec![Object::Integer(0), Object::Array(vec![child.into()])] })?;
    structure.set_object(root, dictionary! { "Type" => "StructTreeRoot", "K" => vec![Object::Reference(child)], "ParentTree" => parents, "ParentTreeNextKey" => 1 });
    structure.get_dictionary_mut(page)?.set(STRUCT_PARENTS, 0);
    structure.catalog_mut()?.set(STRUCT_TREE_ROOT, root);
    let mut bytes = Vec::new();
    structure.save_to(&mut bytes)?;
    Ok(Document::new(bytes, None)?)
}

#[test]
fn assemble_shifts_struct_tree_parent_keys_and_merges_acroform_fields() -> Result<(), Failure> {
    let alpha = tagged(&raw_pdf(&[b"BT /F1 12 Tf 20 80 Td (alpha) Tj ET"])?)?;
    let beta = tagged(&raw_pdf(&[b"BT /F1 12 Tf 20 80 Td (beta) Tj ET"])?)?;
    let doc_a = add_widget_field(&alpha, "AlphaField")?;
    let doc_b = add_widget_field(&beta, "BetaField")?;

    let merged = assemble(nev![Part { document: doc_a, pages: None }, Part { document: doc_b, pages: None }], "rasm-test")?;
    let structure = lopdf::Document::load_mem(merged.data().as_ref())?;
    let catalog = structure.catalog()?;
    let pages = structure.page_iter().collect::<Vec<_>>();
    let form = structure.dereference(catalog.get(ACRO_FORM)?)?.1.as_dict()?;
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
    let parent_tree = structure.dereference(struct_root.get(PARENT_TREE)?)?.1.as_dict()?;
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
    let root = root.ok_or(Failure::Missing(Missing::IndirectStructureRoot))?;
    assert_eq!(parents, [(root, pages[0], 0), (root, pages[1], 0)]);
    assert_eq!(struct_root.get(PARENT_TREE_NEXT_KEY)?.as_i64()?, 2);

    let split_first = split(&merged, [nev![1]], "rasm-test")?;
    let first_struct = lopdf::Document::load_mem(split_first[0].data().as_ref())?;
    let first_form = first_struct.dereference(first_struct.catalog()?.get(ACRO_FORM)?)?.1.as_dict()?;
    let first_fields = first_form.get(FIELDS)?.as_array()?;
    let [field] = first_fields else {
        return Err(Failure::Missing(Missing::OneRetainedField));
    };
    assert_eq!(lopdf::decode_text_string(first_struct.dereference(field)?.1.as_dict()?.get(b"T")?)?, "BetaField");
    Ok(())
}

#[test]
fn assemble_and_split_refuse_out_of_bounds_page_indices() -> Result<(), Failure> {
    let doc = colored_doc(&[[0.4, 0.4, 0.4]], "L", Visibility::Visible)?;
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
    let doc = raw_pdf(&[b"", b""])?;
    let mut named_doc = lopdf::Document::load_mem(doc.data().as_ref())?;
    let pages = named_doc.page_iter().collect::<Vec<_>>();
    let [page, target] = &pages else {
        return Err(Failure::Missing(Missing::TwoPages));
    };
    let dest = Object::Array(vec![Object::Reference(*target), Object::Name(b"Fit".to_vec())]);
    named_doc.catalog_mut()?.set(b"Dests", Dictionary::from_iter([(b"Home".to_vec(), dest)]));
    let link = named_doc.try_add_object(dictionary! {
        "Type" => "Annot",
        "Subtype" => "Link",
        "Rect" => vec![Object::from(0), Object::from(0), Object::from(20), Object::from(20)],
        "Dest" => Object::Name(b"Home".to_vec()),
    })?;
    named_doc.get_dictionary_mut(*page)?.set(ANNOTS, vec![Object::Reference(link)]);
    let mut bytes = Vec::new();
    named_doc.save_to(&mut bytes)?;
    let with_named = Document::new(bytes, None)?;
    let reassembled = assemble(nev![Part { document: with_named, pages: Some(nev![1, 0]) }], "rasm-test")?;
    let check = lopdf::Document::load_mem(reassembled.data().as_ref())?;
    let reordered = check.page_iter().collect::<Vec<_>>();
    let [destination, source] = &reordered else {
        return Err(Failure::Missing(Missing::TwoRearrangedPages));
    };
    let check_annots = check.get_dictionary(*source)?.get(ANNOTS)?.as_array()?;
    let rewritten = check.dereference(&check_annots[0])?.1.as_dict()?;
    assert_eq!(rewritten.get(DEST)?.as_array()?, &[Object::Reference(*destination), Object::Name(b"Fit".to_vec())]);
    Ok(())
}

#[property_test(config = ProptestConfig { cases: 8, ..ProptestConfig::default() })]
fn split_of_assemble_round_trips_page_counts_and_renders_identically(#[strategy = 1..=3_usize] left_pages: usize, #[strategy = 1..=3_usize] right_count: usize) -> Result<(), TestCaseError> {
    let left_colors = [0.2, 0.4, 0.6].into_iter().take(left_pages).map(|red| [red, 0.1, 0.8]).collect::<Vec<_>>();
    let right_colors = [0.2, 0.4, 0.6].into_iter().take(right_count).map(|blue| [0.1, 0.8, blue]).collect::<Vec<_>>();
    let left_doc = colored_doc(&left_colors, "Left", Visibility::Visible).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let right_doc = colored_doc(&right_colors, "Right", Visibility::Visible).map_err(|error| TestCaseError::fail(error.to_string()))?;

    let merged =
        assemble(nev![Part { document: left_doc.clone(), pages: None }, Part { document: right_doc.clone(), pages: None }], "rasm-test").map_err(|error| TestCaseError::fail(error.to_string()))?;
    prop_assert_eq!(merged.pages().len(), left_pages + right_count);

    let left_sel = NEVec::try_from_vec((0..left_pages).collect()).ok_or_else(|| TestCaseError::fail("empty left"))?;
    let right_sel = NEVec::try_from_vec((left_pages..(left_pages + right_count)).collect()).ok_or_else(|| TestCaseError::fail("empty right"))?;
    let pieces = split(&merged, [left_sel, right_sel], "rasm-test").map_err(|error| TestCaseError::fail(error.to_string()))?;
    prop_assert_eq!(pieces[0].pages().len(), left_pages);
    prop_assert_eq!(pieces[1].pages().len(), right_count);

    let raster = low_dpi_raster().map_err(|error| TestCaseError::fail(error.to_string()))?;
    let scores = [(&left_doc, &pieces[0], left_pages), (&right_doc, &pieces[1], right_count)]
        .into_iter()
        .flat_map(|(original, part, count)| (0..count).map(move |index| (original, part, index)))
        .map(|(original, part, index)| compare([(original, index), (part, index)], &raster, &Algorithm::MSSIMSimple).map(|score| score.score).map_err(|error| TestCaseError::fail(error.to_string())))
        .collect::<Result<Vec<_>, _>>()?;
    prop_assert!(scores.iter().all(|&score| score > 0.999), "all corresponding page scores: {:?}", scores);
    Ok(())
}
