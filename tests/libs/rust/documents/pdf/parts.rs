use core::panic::Location;

use lopdf::{Object, decode_text_string, dictionary, text_string};
use nonempty_collections::{NEVec, nev};
use rasm_pdf::PdfError;
use rasm_pdf::editing::assembly::split;
use rasm_pdf::prepress::parts::{Content, Part, Parts, edit, read};

use crate::errors::Failure;
use crate::fixtures::raw_pdf;

// --- [TESTS] ----------------------------------------------------------------------------

#[test]
fn associates_print_jobs_and_finishing_with_actual_page_ranges() -> Result<(), Failure> {
    let source = raw_pdf([b"q Q"; 6])?;
    let (document, ()) = edit(&source, |parts| {
        *parts = Some(Parts {
            root: Part {
                content: Content::Children(nev![
                    Part {
                        content: Content::Children(nev![
                            Part { content: Content::Pages(0..1), metadata: Some(dictionary! { "Stock" => Object::Name(b"Coated".to_vec()) }), .. },
                            Part { content: Content::Pages(1..3), metadata: Some(dictionary! { "Stock" => Object::Name(b"Text".to_vec()) }), .. },
                        ]),
                        metadata: Some(dictionary! { "Recipient" => text_string("Élodie"), "Reprint" => true }),
                        ..
                    },
                    Part { content: Content::Pages(3..6), metadata: Some(dictionary! { "Recipient" => text_string("雨宮") }), .. },
                ]),
                metadata: Some(dictionary! { "Finishing" => dictionary! { "Binding" => Object::Name(b"SaddleStitch".to_vec()) } }),
                ..
            },
            record_level: Some(1),
            level_names: vec!["Job".into(), "Record".into(), "Component".into()],
        });
        Ok(())
    })?;

    assert!(document.bytes().starts_with(source.bytes()));
    let raw = document.structure()?;
    let catalog = raw.catalog()?;
    assert_eq!(catalog.get(b"Version")?.as_name()?, b"2.0");
    let root = catalog.get(b"DPartRoot")?.as_reference()?;
    let job = raw.get_dictionary(root)?.get(b"DPartRootNode")?.as_reference()?;
    let job = raw.get_dictionary(job)?;
    assert_eq!(job.get(b"Parent")?.as_reference()?, root);
    assert!(!job.has(b"Start"));
    let page_ids = raw.page_iter().collect::<Vec<_>>();
    let cover = raw.get_dictionary(page_ids[0])?.get(b"DPart")?.as_reference()?;
    let pages = raw.get_dictionary(page_ids[1])?.get(b"DPart")?.as_reference()?;
    assert_ne!(cover, pages);
    assert_eq!(raw.get_dictionary(cover)?.get(b"Start")?.as_reference()?, page_ids[0]);
    assert!(!raw.get_dictionary(cover)?.has(b"End"));
    assert_eq!(raw.get_dictionary(pages)?.get(b"End")?.as_reference()?, page_ids[2]);
    assert_eq!(raw.get_dictionary(page_ids[2])?.get(b"DPart")?.as_reference()?, pages);

    let parts = read(&document)?.ok_or(Location::caller())?;
    let selected = parts.records().filter(|part| part.metadata.as_ref().and_then(|metadata| metadata.get(b"Reprint").ok()).and_then(|flag| flag.as_bool().ok()) == Some(true));
    let selected = selected.flat_map(Part::pages).collect::<Vec<_>>();
    assert_eq!(selected, [0, 1, 2]);
    let extracted = split(&document, [NEVec::try_from_vec(selected).ok_or(Location::caller())?], "Document parts test")?;
    assert_eq!(extracted.first().ok_or(Location::caller())?.page_count(), 3);
    assert_eq!(parts.level(2).map(Part::pages).collect::<Vec<_>>(), [0..1, 1..3]);
    assert_eq!(parts.root.path(2).map(Part::pages).collect::<Vec<_>>(), [0..6, 0..3, 1..3]);
    assert_eq!(parts.root.path(6).count(), 0);
    let last = parts.records().last().and_then(|part| part.metadata.as_ref()).ok_or(Location::caller())?;
    assert_eq!(decode_text_string(last.get(b"Recipient")?)?, "雨宮");
    Ok(())
}

#[test]
fn preserves_indirect_metadata_attachments_and_unrelated_document_state() -> Result<(), Failure> {
    let original = raw_pdf([b"q Q"; 2])?;
    let (document, (metadata_id, first)) = original.revise(|prior, updates| {
        let root = updates.try_new_object_id()?;
        let parent = updates.try_new_object_id()?;
        let first = updates.try_new_object_id()?;
        let last = updates.try_new_object_id()?;
        let stock = updates.try_add_object(dictionary! { "Type" => Object::Name(b"CIP4_MediaIntent".to_vec()), "Grammage" => 90 })?;
        let metadata = updates.try_add_object(dictionary! { "Stock" => stock })?;
        let files = updates.try_add_object(vec![Object::Dictionary(dictionary! { "Type" => Object::Name(b"Filespec".to_vec()), "F" => text_string("setup.xml"), "AFRelationship" => Object::Name(b"Data".to_vec()) })])?;
        let pages = prior.page_iter().collect::<Vec<_>>();
        let children = updates.try_add_object(vec![Object::Array(vec![first.into()]), Object::Array(vec![last.into()])])?;
        updates.set_object(root, dictionary! { "DPartRootNode" => parent, "RecordLevel" => 1 });
        updates.set_object(parent, dictionary! { "Parent" => root, "DParts" => children });
        updates.set_object(first, dictionary! { "Parent" => parent, "Start" => pages[0], "DPM" => metadata, "AF" => files });
        updates.set_object(last, dictionary! { "Parent" => parent, "Start" => pages[1], "DPM" => metadata });
        pages.into_iter().zip([first, last]).try_for_each(|(id, part)| {
            let mut page = prior.get_dictionary(id)?.clone();
            page.set("DPart", part);
            updates.set_object(id, page);
            Ok::<_, lopdf::Error>(())
        })?;
        let mut catalog = prior.catalog()?.clone();
        catalog.set("DPartRoot", root);
        catalog.set("Lang", text_string("fr-CA"));
        updates.set_object(prior.trailer.get(b"Root")?.as_reference()?, catalog);
        Ok((metadata, first))
    })?;

    let (unchanged, ()) = edit(&document, |_| Ok(()))?;
    assert_eq!(unchanged.bytes(), document.bytes());

    let (revised, ()) = edit(&document, |parts| match parts.as_mut().map(|parts| &mut parts.root.content) {
        Some(Content::Children(children)) => {
            children.first_mut().metadata.as_mut().ok_or(PdfError::Parts("fixture metadata is missing"))?.set("Inspected", true);
            Ok(())
        }
        _ => Err(PdfError::Parts("fixture parts are missing")),
    })?;
    let raw = revised.structure()?;
    let parts = read(&revised)?.ok_or(Location::caller())?;
    let catalog = raw.catalog()?;
    assert!(revised.bytes().starts_with(document.bytes()));
    assert_eq!(decode_text_string(catalog.get(b"Lang")?)?, "fr-CA");
    assert!(raw.get_dictionary(first)?.has(b"AF"));
    assert!(!raw.get_dictionary(metadata_id)?.has(b"Inspected"));
    let records = parts.records().collect::<Vec<_>>();
    let [cover, body] = [records[0], records[1]].map(|part| part.metadata.as_ref().ok_or(Location::caller()));
    let (cover, body) = (cover?, body?);
    assert!(cover.get(b"Inspected")?.as_bool()?);
    assert_eq!(cover.get(b"Stock")?.as_reference()?, body.get(b"Stock")?.as_reference()?);
    assert!(!body.has(b"Inspected"));
    Ok(())
}

#[test]
fn refuses_invalid_ranges_and_backlinks_and_removes_a_tree_atomically() -> Result<(), Failure> {
    let source = raw_pdf([b"q Q"; 3])?;
    assert!(read(&source)?.is_none());
    let (same, ()) = edit(&source, |_| Ok(()))?;
    assert_eq!(source.bytes(), same.bytes());

    let author = |range| edit(&source, |parts| {
        *parts = Some(Parts { root: Part { content: Content::Pages(range), .. }, .. });
        Ok(())
    });
    for range in [0..4, 0..0, 1..3, 0..2] {
        assert!(matches!(author(range), Err(PdfError::Parts(_))));
    }

    let (document, ()) = author(0..3)?;
    let (damaged, ()) = document.revise(|prior, updates| {
        let page = prior.page_iter().nth(1).ok_or(PdfError::Parts("fixture page is missing"))?;
        let mut dictionary = prior.get_dictionary(page)?.clone();
        drop(dictionary.remove(b"DPart"));
        updates.set_object(page, dictionary);
        Ok(())
    })?;
    assert!(matches!(read(&damaged), Err(PdfError::Parts(_))));

    let (repartitioned, ()) = edit(&document, |parts| {
        let root = &mut parts.as_mut().ok_or(PdfError::Parts("fixture parts are missing"))?.root;
        root.content = Content::Children(nev![Part { content: Content::Pages(0..2), .. }, Part { content: Content::Pages(2..3), .. }]);
        Ok(())
    })?;
    let parts = read(&repartitioned)?.ok_or(Location::caller())?;
    assert_eq!(parts.level(1).map(Part::pages).collect::<Vec<_>>(), [0..2, 2..3]);

    let (cleared, ()) = edit(&repartitioned, |parts| {
        *parts = None;
        Ok(())
    })?;
    assert!(read(&cleared)?.is_none());
    let raw = cleared.structure()?;
    assert!(raw.page_iter().all(|page| raw.get_dictionary(page).is_ok_and(|dictionary| !dictionary.has(b"DPart"))));
    assert_eq!(cleared.page_count(), 3);
    Ok(())
}
