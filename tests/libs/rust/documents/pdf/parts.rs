use core::ops::Range;
use core::panic::Location;
use core::{assert_matches, iter};

use lopdf::{Object, decode_text_string, dictionary, text_string};
use nonempty_collections::{NEVec, nev};
use rasm_pdf::PdfError;
use rasm_pdf::editing::assembly::split;
use rasm_pdf::prepress::parts::{Content, Part, PartError, Parts, edit, read};
use rstest::rstest;

use crate::errors::Failure;
use crate::fixtures::raw_pdf;

// --- [TESTS] ---------------------------------------------------------------------------

// --- [EDITING]

#[test]
fn associates_print_jobs_and_finishing_with_actual_page_ranges() -> Result<(), Failure> {
    let source = raw_pdf([b"q Q"; 6])?;
    let (document, ()) = edit(&source, |parts| {
        *parts = Some(Parts {
            root: Part {
                content: Content::Children(nev![
                    Part {
                        content: Content::Children(nev![Part { content: Content::Pages(0..1), metadata: Some(dictionary! { "Stock" => Object::Name(b"Coated".to_vec()) }), .. }, Part {
                            content: Content::Pages(1..3),
                            metadata: Some(dictionary! { "Stock" => Object::Name(b"Text".to_vec()) }),
                            ..
                        },]),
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
    let selected = parts
        .records()
        .filter(|part| part.metadata.as_ref().and_then(|metadata| metadata.as_hashmap().get(b"Reprint".as_slice())) == Some(&Object::Boolean(true)))
        .flat_map(Part::pages)
        .collect::<Vec<_>>();
    assert_eq!(selected, [0, 1, 2]);
    let extracted = split(&document, [NEVec::try_from_vec(selected).ok_or(Location::caller())?], "Document parts test")?;
    let [reprint] = extracted.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(reprint.page_count(), 3);
    let tree = read(reprint)?.ok_or(Location::caller())?;
    assert_eq!(tree.level_names, ["Job", "Record", "Component"]);
    let records = tree.records().map(Part::pages).collect::<Vec<_>>();
    assert_matches!(records.as_slice(), [span] if *span == (0..3));
    assert_eq!(tree.level(2).map(Part::pages).collect::<Vec<_>>(), [0..1, 1..3]);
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
        let files = updates.try_add_object(vec![Object::Dictionary(
            dictionary! { "Type" => Object::Name(b"Filespec".to_vec()), "F" => text_string("setup.xml"), "AFRelationship" => Object::Name(b"Data".to_vec()) },
        )])?;
        let pages = prior.page_iter().collect::<Vec<_>>();
        let children = updates.try_add_object(vec![Object::Array(vec![first.into()]), Object::Array(vec![last.into()])])?;
        updates.set_object(root, dictionary! { "DPartRootNode" => parent, "RecordLevel" => 1 });
        updates.set_object(parent, dictionary! { "Parent" => root, "DParts" => children });
        updates.set_object(first, dictionary! { "Parent" => parent, "Start" => pages[0], "DPM" => metadata, "AF" => files });
        updates.set_object(last, dictionary! { "Parent" => parent, "Start" => pages[1], "DPM" => metadata });
        iter::zip(pages, [first, last]).try_for_each(|(id, part)| {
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

    let (revised, inspected) = edit(&document, |parts| {
        let record = parts.as_mut().and_then(|tree| tree.records_mut().next());
        Ok(record.and_then(|part| part.metadata.as_mut()).map(|metadata| metadata.set("Inspected", true)))
    })?;
    inspected.ok_or(Location::caller())?;
    let raw = revised.structure()?;
    let parts = read(&revised)?.ok_or(Location::caller())?;
    let catalog = raw.catalog()?;
    assert!(revised.bytes().starts_with(document.bytes()));
    assert_eq!(decode_text_string(catalog.get(b"Lang")?)?, "fr-CA");
    assert!(raw.get_dictionary(first)?.has(b"AF"));
    assert!(!raw.get_dictionary(metadata_id)?.has(b"Inspected"));
    let records = parts.records().map(|part| part.metadata.as_ref().ok_or(Location::caller())).collect::<Result<Vec<_>, _>>()?;
    let [cover, body] = records.as_array::<2>().ok_or(Location::caller())?;
    assert!(cover.get(b"Inspected")?.as_bool()?);
    assert_eq!(cover.get(b"Stock")?.as_reference()?, body.get(b"Stock")?.as_reference()?);
    assert!(!body.has(b"Inspected"));
    Ok(())
}

// --- [VALIDATION]

#[rstest]
#[case::beyond_last_page(0..4, 0)]
#[case::empty_leaf(0..0, 0)]
#[case::missing_first_page(1..3, 0)]
#[case::missing_last_page(0..2, 2)]
fn leaf_ranges_partition_the_page_tree(#[case] range: Range<usize>, #[case] next: usize) -> Result<(), Failure> {
    let source = raw_pdf([b"q Q"; 3])?;
    let result = edit(&source, |parts| {
        *parts = Some(Parts { root: Part { content: Content::Pages(range), .. }, .. });
        Ok(())
    });
    assert_matches!(result, Err(PdfError::Parts(PartError::Partition(page))) if page == next);
    Ok(())
}

#[test]
fn refuses_invalid_backlinks_and_removes_a_tree_atomically() -> Result<(), Failure> {
    let source = raw_pdf([b"q Q"; 3])?;
    assert!(read(&source)?.is_none());
    let (same, ()) = edit(&source, |_| Ok(()))?;
    assert_eq!(source.bytes(), same.bytes());

    let (document, ()) = edit(&source, |parts| {
        *parts = Some(Parts { root: Part { content: Content::Pages(0..3), .. }, .. });
        Ok(())
    })?;
    let middle = document.structure()?.page_iter().nth(1).ok_or(Location::caller())?;
    let (damaged, ()) = document.revise(|prior, updates| {
        let mut dictionary = prior.get_dictionary(middle)?.clone();
        drop(dictionary.remove(b"DPart"));
        updates.set_object(middle, dictionary);
        Ok(())
    })?;
    assert_matches!(read(&damaged), Err(PdfError::Parts(PartError::Backlink { page, .. })) if page == middle);

    let (repartitioned, changed) = edit(&document, |parts| {
        Ok(parts.as_mut().map(|tree| {
            tree.root.content = Content::Children(nev![Part { content: Content::Pages(0..2), .. }, Part { content: Content::Pages(2..3), .. }]);
        }))
    })?;
    changed.ok_or(Location::caller())?;
    let tree = read(&repartitioned)?.ok_or(Location::caller())?;
    assert_eq!(tree.level(1).map(Part::pages).collect::<Vec<_>>(), [0..2, 2..3]);

    let (cleared, ()) = edit(&repartitioned, |parts| {
        *parts = None;
        Ok(())
    })?;
    assert!(read(&cleared)?.is_none());
    let raw = cleared.structure()?;
    let retained = raw.page_iter().map(|page| raw.get_dictionary(page).map(|dictionary| dictionary.has(b"DPart"))).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(retained, [false; 3]);
    assert_eq!(cleared.page_count(), 3);
    Ok(())
}
