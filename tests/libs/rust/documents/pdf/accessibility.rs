use core::assert_matches;
use core::panic::Location;

use lopdf::{Object, ObjectId, Stream, decode_text_string, dictionary, text_string};
use pdf_oxide::document::ReadingOrder;
use pdf_oxide::pipeline::page_reading_order;
use pdf_writer::types::{AnnotationType, StructRole};
use pdf_writer::writers::StructTreeRoot;
use pdf_writer::{Finish as _, Name, Pdf, Ref, Str, TextStr};
use rasm_pdf::Document;
use rasm_pdf::accessibility::{Change, Child, RemediationError, tree};
use rasm_pdf::extraction::text::pages;

use crate::errors::Failure;
use crate::fixtures::{RAW_SIZE, raw_pages, raw_pdf};

// --- [FIXTURES] ------------------------------------------------------------------------

fn tagged() -> Result<(Document, [ObjectId; 7]), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let [root, publication, intro, section, detail, note, parents, order] = core::array::from_fn(|_| ids.bump());
    let (pages, [first, second]) = raw_pages(
        &mut pdf,
        &mut ids,
        RAW_SIZE,
        [b"/P << /MCID 0 >> BDC BT /F1 12 Tf 20 60 Td (Introduction) Tj ET EMC", b"/P << /MCID 0 >> BDC BT /F1 12 Tf 20 60 Td (Documentation) Tj ET EMC"],
        |index, page| {
            page.struct_parents([0, 1][index]);
            (index == 1).then(|| {
                page.annotations([note]);
            });
        },
    )?;
    pdf.struct_element(publication).kind(StructRole::Document).parent(root).page(first).pair(Name(b"K"), order);
    pdf.indirect(order).array().items([intro, section]);
    pdf.struct_element(intro).kind(StructRole::P).parent(publication).id(Str(b"intro")).pair(Name(b"K"), 0).pair(Name(b"Extension"), TextStr("Retained"));
    let mut tag = pdf.struct_element(section);
    tag.kind(StructRole::Sect).parent(publication).page(second);
    let mut kids = tag.children();
    kids.object_ref().object(note);
    kids.struct_element(detail);
    kids.finish();
    tag.finish();
    pdf.struct_element(detail).kind(StructRole::P).parent(section).marked_content_child().page(second).marked_content_id(0);
    pdf.annotation(note).subtype(AnnotationType::Text).rect(pdf_writer::Rect::new(4.0, 4.0, 12.0, 12.0)).page(second).contents(TextStr("Footnote")).pair(Name(b"StructParent"), 2);
    let mut tag_root = pdf.indirect(root).start::<StructTreeRoot<'_>>();
    tag_root.child(publication).parent_tree_next_key(3).pair(Name(b"ParentTree"), parents);
    tag_root.id_tree().names().insert(Str(b"intro"), intro);
    tag_root.finish();
    let mut parent_tree = pdf.indirect(parents).dict();
    let mut numbers = parent_tree.insert(Name(b"Nums")).array();
    numbers.item(0).push().array().item(intro);
    numbers.item(1).push().array().item(detail);
    numbers.item(2).item(section);
    numbers.finish();
    parent_tree.finish();
    let mut catalog = pdf.catalog(ids.bump());
    catalog.pages(pages).pair(Name(b"StructTreeRoot"), root);
    catalog.mark_info().marked(true);
    catalog.finish();
    let objects = [root, publication, intro, section, detail, note, parents].try_map(|reference| u32::try_from(reference.get()).map(|id| (id, 0)))?;
    Ok((Document::new(pdf.finish(), None)?, objects))
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [TOPOLOGY]

#[test]
fn logical_walk_keeps_content_slots_and_survives_distinct_page_owners() -> Result<(), Failure> {
    let (document, [_, publication, intro, section, detail, note, _]) = tagged()?;
    let source = document.structure()?;
    let pages = source.page_iter().collect::<Vec<_>>();
    let tags = tree(&document)?.ok_or(Location::caller())?;
    assert_eq!(tags.roots(), [Child::Element(publication)]);
    assert_eq!(tags.get(intro).ok_or(Location::caller())?.parent, Some(publication));
    let walk = tags.reading_order().collect::<Vec<_>>();
    assert_eq!(walk, [
        (None, &Child::Element(publication)),
        (Some(publication), &Child::Element(intro)),
        (Some(intro), &Child::Marked { page: Some(pages[0]), stream: None, stream_owner: None, mcid: 0 }),
        (Some(publication), &Child::Element(section)),
        (Some(section), &Child::Object { page: Some(pages[1]), object: note }),
        (Some(section), &Child::Element(detail)),
        (Some(detail), &Child::Marked { page: Some(pages[1]), stream: None, stream_owner: None, mcid: 0 }),
    ]);
    assert!(tree(&raw_pdf([b""])?)?.is_none());
    Ok(())
}

#[test]
fn reordering_and_reparenting_keep_streams_parent_tree_identifiers_and_unknown_keys() -> Result<(), Failure> {
    let (document, [root, publication, intro, section, detail, _, parents]) = tagged()?;
    let tags = tree(&document)?.ok_or(Location::caller())?;
    let revised = tags.revise([Change::Order { parent: Some(section), positions: vec![1, 0] }, Change::Move { element: intro, parent: section, slot: 1 }, Change::Properties {
        element: intro,
        patch: dictionary! { "Alt" => text_string("Présentation détaillée"), "Lang" => text_string("fr-CA"), "S" => "H1" },
    }])?;
    assert!(revised.bytes().starts_with(document.bytes()));
    let prior = document.structure()?;
    let current = revised.structure()?;
    assert_eq!(current.revision_count(), prior.revision_count() + 1);
    assert_eq!(current.get_object(parents)?, prior.get_object(parents)?);
    assert_eq!(current.get_object(root)?, prior.get_object(root)?);
    prior.page_iter().try_for_each(|page| {
        assert_eq!(current.get_dictionary(page)?, prior.get_dictionary(page)?);
        assert_eq!(current.get_page_content(page), prior.get_page_content(page));
        Ok::<_, lopdf::Error>(())
    })?;
    let intro_tag = current.get_dictionary(intro)?;
    assert_eq!(intro_tag.get(b"P")?.as_reference()?, section);
    assert_eq!(intro_tag.get(b"Pg")?.as_reference()?, prior.page_iter().next().ok_or(Location::caller())?);
    assert_eq!(intro_tag.get(b"ID")?.as_str()?, b"intro");
    assert_eq!(decode_text_string(intro_tag.get(b"Extension")?)?, "Retained");
    assert_eq!(decode_text_string(intro_tag.get(b"Alt")?)?, "Présentation détaillée");
    let updated = tree(&revised)?.ok_or(Location::caller())?;
    assert_eq!(updated.get(publication).ok_or(Location::caller())?.children, [Child::Element(section)]);
    let order = &updated.get(section).ok_or(Location::caller())?.children;
    assert_matches!(order, [Child::Element(first), Child::Element(second), Child::Object { .. }] if (*first, *second) == (detail, intro));
    let native = revised.engine()?.structure_element_by_id(b"intro")?.ok_or(Location::caller())?;
    assert_eq!(native.alt_text.as_deref(), Some("Présentation détaillée"));
    assert_eq!(native.lang.as_deref(), Some("fr-CA"));
    Ok(())
}

#[test]
fn invalid_topology_leaves_the_document_unchanged() -> Result<(), Failure> {
    let (document, [_, publication, intro, section, detail, _, _]) = tagged()?;
    let tags = tree(&document)?.ok_or(Location::caller())?;
    assert_matches!(
        tags.revise([Change::Properties { element: intro, patch: dictionary! { "Alt" => text_string("discard") } }, Change::Move { element: section, parent: detail, slot: 0 },]),
        Err(RemediationError::Cycle { .. })
    );
    assert!(!document.structure()?.get_dictionary(intro)?.has(b"Alt"));
    assert_matches!(tags.revise([Change::Order { parent: Some(publication), positions: vec![0, 0] }]), Err(RemediationError::Order(Some(id))) if id == publication);
    assert_matches!(tags.revise([Change::Properties { element: intro, patch: dictionary! { "Pg" => Object::Null } }]), Err(RemediationError::Property { .. }));
    let unchanged = tags.revise(core::iter::repeat_with(|| Change::Order { parent: Some(publication), positions: vec![1, 0] }).take(2))?;
    assert_eq!(unchanged.bytes(), document.bytes());
    let (repeated, ()) = document.rewrite(|draft| {
        draft.get_dictionary_mut(detail)?.set(b"K", intro);
        Ok(())
    })?;
    assert_matches!(tree(&repeated), Err(RemediationError::Repeated { element, first, second }) if (element, first, second) == (intro, Some(publication), Some(detail)));
    Ok(())
}

// --- [CONTENT]

#[test]
fn moving_content_updates_reverse_lookup_and_preserves_original_page_anchors() -> Result<(), Failure> {
    let (base, [_, _, intro, section, detail, note, parents]) = tagged()?;
    let (document, numbers) = base.rewrite(|draft| {
        let mut leaves = draft.get_dictionary(parents)?.clone();
        let mut values = leaves.remove(b"Nums").ok_or_else(|| lopdf::Error::DictKey("Nums".to_owned()))?;
        let entries = values.as_array_mut()?;
        let owner = draft.try_add_object(entries[1].clone())?;
        entries[1] = Object::Reference(owner);
        entries.extend([Object::Integer(3), Object::Reference(owner)]);
        let numbers = draft.try_add_object(values)?;
        leaves.set(b"Nums", numbers);
        leaves.set(b"Limits", vec![Object::Integer(0), Object::Integer(3)]);
        let leaf = draft.try_add_object(leaves)?;
        draft.set_object(parents, dictionary! { "Kids" => vec![Object::Reference(leaf)] });
        Ok(numbers)
    })?;
    let prior = document.structure()?;
    let pages = prior.page_iter().collect::<Vec<_>>();
    let revised = tree(&document)?.ok_or(Location::caller())?.revise([Change::Transfer { from: (intro, 0), to: (detail, 1) }, Change::Transfer { from: (section, 0), to: (intro, 0) }])?;
    let current = revised.structure()?;
    let values = current.get_object(numbers)?.as_array()?;
    assert_eq!(current.dereference(&values[1])?.1.as_array()?.as_slice(), [Object::Reference(detail)]);
    assert_eq!(values[3].as_array()?.as_slice(), [Object::Reference(detail)]);
    assert_eq!(values[5].as_reference()?, intro);
    assert_eq!(current.dereference(&values[7])?.1.as_array()?.as_slice(), [Object::Reference(intro)]);
    let tags = tree(&revised)?.ok_or(Location::caller())?;
    assert_eq!(tags.get(detail).ok_or(Location::caller())?.children, [Child::Marked { page: Some(pages[1]), stream: None, stream_owner: None, mcid: 0 }, Child::Marked {
        page: Some(pages[0]),
        stream: None,
        stream_owner: None,
        mcid: 0
    },]);
    assert_eq!(tags.get(intro).ok_or(Location::caller())?.children, [Child::Object { page: Some(pages[1]), object: note }]);
    assert_eq!(prior.get_dictionary(note)?, current.get_dictionary(note)?);
    let native = revised.engine()?;
    assert_eq!(native.structure_element_for_content(0, 0)?.and_then(|value| value.object).map(|id| (id.id, id.r#gen)), Some(detail));
    assert_eq!(native.structure_element_for_parent_key(2)?.and_then(|value| value.object).map(|id| (id.id, id.r#gen)), Some(intro));
    Ok(())
}

#[test]
fn form_and_page_marked_content_with_the_same_mcid_keep_separate_owners() -> Result<(), Failure> {
    let (base, [root, _, intro, _, detail, _, owner_tree]) = tagged()?;
    let (document, (page, form)) = base.rewrite(|draft| {
        let page = draft.page_iter().next().ok_or(lopdf::Error::PageNumberNotFound(1))?;
        let page_node = draft.get_dictionary(page)?;
        let mut resources = draft.get_dictionary(page_node.get(b"Parent")?.as_reference()?)?.get(b"Resources")?.as_dict()?.clone();
        let media = page_node.get(b"MediaBox")?.clone();
        let group = dictionary! { "Type" => "OCG", "Name" => text_string("Alternate text") };
        let [hidden, shown] = [group.clone(), group].try_map(|layer| draft.try_add_object(layer))?;
        draft.catalog_mut()?.set(b"OCProperties", dictionary! {
            "OCGs" => vec![Object::Reference(hidden), Object::Reference(shown)],
            "D" => dictionary! { "BaseState" => "ON", "OFF" => vec![Object::Reference(hidden)] },
        });
        let form = draft.try_add_object(Stream::new(
            dictionary! { "Type" => "XObject", "Subtype" => "Form", "BBox" => media, "Resources" => resources.clone(), "StructParents" => 3 },
            b"/Span << /MCID 0 >> BDC BT /F1 12 Tf 20 30 Td (Form text) Tj ET EMC".to_vec(),
        ))?;
        resources.set(b"XObject", dictionary! { "Asset" => form });
        resources.set(b"Properties", dictionary! { "Suppressed" => hidden, "Shown" => shown });
        draft.get_dictionary_mut(page)?.set(b"Resources", resources);
        draft.add_page_contents(
            page,
            concat!("/Asset Do\n", "/OC /Suppressed BDC BT /F1 12 Tf 20 20 Td (Omitted layer) Tj ET EMC\n", "/OC /Shown BDC BT /F1 12 Tf 20 10 Td (Visible layer) Tj ET EMC\n",).as_bytes().to_vec(),
        )?;
        draft.get_dictionary_mut(intro)?.set(b"K", vec![Object::Integer(0), Object::Dictionary(dictionary! { "Type" => "MCR", "MCID" => 0, "Stm" => form })]);
        let mut revised = draft.get_dictionary(owner_tree)?.clone();
        revised.get_mut(b"Nums")?.as_array_mut()?.extend([Object::Integer(3), Object::Array(vec![Object::Reference(intro)])]);
        draft.get_dictionary_mut(root)?.set(b"ParentTree", revised);
        draft.get_dictionary_mut(root)?.set(b"ParentTreeNextKey", 4);
        Ok((page, form))
    })?;
    let tags = tree(&document)?.ok_or(Location::caller())?;
    let logical = |pdf: &Document| -> Result<String, Failure> { Ok(page_reading_order(&pdf.engine()?, 0)?.into_iter().map(|span| span.span.text).collect()) };
    let ordered = |text: &str, first: &str, second: &str| text.split_once(first).is_some_and(|(_, rest)| rest.contains(second));
    assert!(ordered(&logical(&document)?, "Introduction", "Form text"));
    let reordered = tags.revise([Change::Order { parent: Some(intro), positions: vec![1, 0] }])?;
    assert!(ordered(&logical(&reordered)?, "Form text", "Introduction"));
    let positioned = pages(&reordered, [0], ReadingOrder::Structure)?.next().ok_or(Location::caller())??;
    assert!(ordered(positioned.as_ref(), "Form text", "Introduction"));
    assert!(!positioned.as_ref().contains("Omitted layer"));
    assert!(positioned.as_ref().contains("Visible layer"));
    let revised = tags.revise([Change::Transfer { from: (intro, 1), to: (detail, 1) }])?;
    let updated = tree(&revised)?.ok_or(Location::caller())?;
    assert_eq!(updated.get(intro).ok_or(Location::caller())?.children, [Child::Marked { page: Some(page), stream: None, stream_owner: None, mcid: 0 }]);
    assert_eq!(updated.get(detail).ok_or(Location::caller())?.children.get(1), Some(&Child::Marked { page: Some(page), stream: Some(form), stream_owner: None, mcid: 0 }));
    let native = revised.engine()?;
    assert_eq!(native.structure_element_for_content(0, 0)?.and_then(|value| value.object).map(|id| (id.id, id.r#gen)), Some(intro));
    let structure = revised.structure()?;
    let parent_tree = structure.get_dictionary(root)?.get(b"ParentTree")?.as_dict()?;
    assert_eq!(parent_tree.get(b"Nums")?.as_array()?.last().ok_or(Location::caller())?.as_array()?.as_slice(), [Object::Reference(detail)]);
    Ok(())
}
