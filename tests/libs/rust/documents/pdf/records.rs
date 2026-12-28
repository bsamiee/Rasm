use core::panic::Location;
use std::collections::BTreeMap;

use lopdf::{Object, ObjectId, decode_text_string, dictionary, text_string};
use nonempty_collections::nev;
use pdf_oxide::viewer::{Collection, CollectionValue};
use rasm_pdf::attachments::portfolio::{self, Column, Field};
use rasm_pdf::attachments::{self, Association, Binding, Embedding, Replacement, Revision};
use rasm_pdf::editing::assembly::{self, Part};
use rasm_pdf::prepress::parts::{self, Content, Parts};
use rasm_pdf::{Document, Scope};

use crate::errors::Failure;
use crate::fixtures::raw_pdf;

// --- [FIXTURES] ------------------------------------------------------------------------

fn backlinks(document: &Document) -> Result<Vec<ObjectId>, Failure> {
    let raw = document.structure()?;
    Ok(raw.page_iter().map(|page| raw.get_dictionary(page)?.get(b"DPart")?.as_reference()).collect::<Result<_, _>>()?)
}

fn recipients(document: &Document) -> Result<BTreeMap<String, CollectionValue>, Failure> {
    document
        .engine()?
        .collection_items()?
        .into_iter()
        .map(|item| {
            let [(_, cell)] = item.values.as_array::<1>().ok_or(Location::caller())?;
            Ok((item.name, cell.value.clone()))
        })
        .collect()
}

fn statement(recipient: &str, weight: i64, names: &[&str]) -> Result<Document, Failure> {
    let (source, paper) = raw_pdf([b"0 g", b"0.5 g", b"1 g"])?.rewrite(|structure| Ok(structure.try_add_object(dictionary! { "Grammage" => weight })?))?;
    let (document, ()) = parts::edit(&source, |tree| {
        *tree = Some(Parts {
            root: parts::Part { content: Content::Pages(0..source.page_count()), metadata: Some(dictionary! { "Recipient" => text_string(recipient), "Paper" => paper }), .. },
            record_level: Some(0),
            level_names: vec!["Recipient".into()],
        });
        Ok(())
    })?;
    let raw = document.structure()?;
    let record = raw.get_dictionary(raw.page_iter().next().ok_or(Location::caller())?)?.get(b"DPart")?.as_reference()?;
    let attached = attachments::add(&document, [Embedding {
        filename: "statement.csv",
        bytes: format!("recipient\n{recipient}").into_bytes(),
        media_type: Some(b"text/csv"),
        names,
        associated_with: &[Scope::Object(record)],
        relationship: Some(b"Data"),
        ..
    }])?;
    Ok(portfolio::write(&attached, &Collection::default(), [Column { key: "Recipient", label: "Recipient", field: Field::Text, .. }], [("明細", [(
        "Recipient",
        CollectionValue::Text(recipient.to_owned()),
        None,
    )])])?)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn revising_a_repeated_record_preserves_the_other_copies_and_their_shared_assets() -> Result<(), Failure> {
    let copies = assembly::split(&statement("Lina", 90, &["明細"])?, [nev![1, 2, 0, 0]], "Reprints")?;
    let [batch] = copies.as_array::<1>().ok_or(Location::caller())?;
    let (revised, changed) = parts::edit(batch, |parts| {
        let record = parts.as_mut().and_then(|tree| tree.records_mut().nth(1));
        Ok(record.and_then(|proof| proof.metadata.as_mut()).map(|metadata| metadata.set("Route", text_string("Proof"))))
    })?;
    changed.ok_or(Location::caller())?;
    let owners = backlinks(&revised)?;
    let &[opening, continuation, proof, final_copy] = owners.as_array::<4>().ok_or(Location::caller())?;
    assert_eq!(opening, continuation);
    let files = attachments::read(&revised)?;
    let [indexed] = files.as_array::<1>().ok_or(Location::caller())?;
    let edition = attachments::associate(&revised, [Association { scope: Scope::Object(proof), relationship: Some(b"Supplement") }], |file| file.id == indexed.id)?;
    let parts = parts::read(&edition)?.ok_or(Location::caller())?;
    assert_eq!(parts.record_level, Some(1));
    assert_eq!(parts.level_names, ["Document", "Recipient"]);
    let records = parts
        .records()
        .map(|part| {
            let metadata = part.metadata.as_ref().ok_or(Location::caller())?;
            let route = metadata.as_hashmap().get(b"Route".as_slice()).map(decode_text_string).transpose()?;
            Ok::<_, Failure>((part.pages(), route, metadata.get(b"Paper")?.as_reference()?))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let raw = edition.structure()?;
    let paper = records.first().ok_or(Location::caller())?.2;
    assert_eq!(raw.get_dictionary(paper)?.get(b"Grammage")?.as_i64()?, 90);
    assert_eq!(records, [(0..2, None, paper), (2..3, Some("Proof".to_owned()), paper), (3..4, None, paper)]);
    let attached = attachments::read(&edition)?;
    let [original, supplement] = attached.as_array::<2>().ok_or(Location::caller())?;
    let association = |object| attachments::Location::Associated { object, path: Vec::new(), property: b"AF" };
    assert_eq!((original.id, original.relationship, supplement.relationship), (indexed.id, Some(b"Data".as_slice()), Some(b"Supplement".as_slice())));
    assert_eq!(original.locations, [attachments::Location::Name("明細".into()), association(opening), association(final_copy)]);
    assert_eq!(supplement.locations, [association(proof)]);
    let stream = |id| raw.get_dictionary(id)?.get_deref(b"EF", raw)?.as_dict()?.get(b"UF")?.as_reference();
    assert_eq!(stream(original.id.ok_or(Location::caller())?)?, stream(supplement.id.ok_or(Location::caller())?)?);
    assert_eq!(supplement.files.first().bytes()?.as_ref(), b"recipient\nLina");
    Ok(())
}

#[test]
fn interleaved_reprints_share_their_own_portfolio_file_and_stock() -> Result<(), Failure> {
    let batch = assembly::assemble(nev![Part { document: statement("Lina", 90, &["明細"])?, pages: None }, Part { document: statement("Noé", 120, &["明細", "明細 2"])?, pages: None },], "Reprints")?;
    let selections = assembly::split(&batch, [nev![1, 2, 4, 0, 0, 5]], "Reprints")?;
    let [reprint] = selections.as_array::<1>().ok_or(Location::caller())?;
    let tree = parts::read(reprint)?.ok_or(Location::caller())?;
    let raw = reprint.structure()?;
    let sheets = backlinks(reprint)?;
    let &[first, continuation, second, restart, duplicate, last] = sheets.as_array::<6>().ok_or(Location::caller())?;
    assert_eq!(first, continuation);
    assert_ne!(restart, duplicate);

    let files = attachments::read(reprint)?;
    let attachment = |alias: &str| files.iter().find(|file| file.locations.iter().any(|location| matches!(location, attachments::Location::Name(name) if name == alias))).ok_or(Location::caller());
    let lina = attachment("明細")?;
    let noe = attachment("明細 3")?;
    assert_eq!((files.len(), attachment("明細 2")?.id), (2, noe.id));
    assert_eq!(lina.files.first().bytes()?.as_ref(), b"recipient\nLina");
    assert_eq!(noe.files.first().bytes()?.as_ref(), "recipient\nNoé".as_bytes());
    assert_eq!(
        recipients(reprint)?,
        BTreeMap::from([("明細".into(), CollectionValue::Text("Lina".into())), ("明細 2".into(), CollectionValue::Text("Noé".into())), ("明細 3".into(), CollectionValue::Text("Noé".into())),])
    );

    let records = tree
        .records()
        .map(|record| {
            let metadata = record.metadata.as_ref().ok_or(Location::caller())?;
            let weight = metadata.get_deref(b"Paper", raw)?.as_dict()?.get(b"Grammage")?.as_i64()?;
            let [source] = record.properties.as_ref().ok_or(Location::caller())?.get_deref(b"AF", raw)?.as_array()?.as_array::<1>().ok_or(Location::caller())?;
            Ok::<_, Failure>((record.pages(), decode_text_string(metadata.get(b"Recipient")?)?, weight, Some(source.as_reference()?)))
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(records, [
        (0..2, "Lina".into(), 90, lina.id),
        (2..3, "Noé".into(), 120, noe.id),
        (3..4, "Lina".into(), 90, lina.id),
        (4..5, "Lina".into(), 90, lina.id),
        (5..6, "Noé".into(), 120, noe.id),
    ]);
    let association = |object| attachments::Location::Associated { object, path: Vec::new(), property: b"AF" };
    assert_eq!(lina.locations, [attachments::Location::Name("明細".into()), association(first), association(restart), association(duplicate)]);
    assert_eq!(noe.locations, [attachments::Location::Name("明細 2".into()), attachments::Location::Name("明細 3".into()), association(second), association(last)]);

    let alias = "明細 3";
    let (indexed, [root, entries, action]) = reprint.rewrite(|structure| {
        let mut names = structure.catalog()?.get_deref(b"Names", structure)?.as_dict()?.clone();
        let mut root = names.get_deref(b"EmbeddedFiles", structure)?.as_dict()?.clone();
        let entries = structure.try_add_object(root.get_deref(b"Names", structure)?.clone())?;
        root.set("Names", entries);
        let root = structure.try_add_object(root)?;
        names.set("EmbeddedFiles", root);
        let action = structure.try_add_object(dictionary! {
            "S" => "GoToE", "D" => vec![Object::Integer(0), Object::from("Fit")], "T" => dictionary! { "R" => "C", "N" => text_string(alias) },
        })?;
        let mut collection = structure.catalog()?.get_deref(b"Collection", structure)?.as_dict()?.clone();
        collection.set("D", text_string(alias));
        let catalog = structure.catalog_mut()?;
        catalog.set("Collection", collection);
        catalog.set("OpenAction", action);
        catalog.set("Names", names);
        Ok([root, entries, action])
    })?;
    let proof = raw_pdf([b"0.25 g"])?;
    let selected = [attachments::Location::Name(alias.into()), association(last)];
    let revised = attachments::revise(&indexed, |file| {
        (file.id == noe.id).then(|| Revision {
            filename: Some("proof.pdf"),
            bindings: selected.iter().cloned().map(|location| (location, Binding::Revised)).collect(),
            payload: Some(Replacement { bytes: proof.bytes().to_vec(), media_type: Some(b"application/pdf"), .. }),
            ..
        })
    })?;
    let settings = revised.engine()?.viewer_settings()?.collection.ok_or(Location::caller())?;
    assert_eq!(settings.initial_document.as_deref(), Some(alias));
    let edition = portfolio::write(&revised, &settings, [], [(alias, [("Recipient", CollectionValue::Text("Noé · Proof".into()), None)])])?;
    let revised_files = attachments::read(&edition)?;
    let [unchanged, original, private] = revised_files.as_array::<3>().ok_or(Location::caller())?;
    assert_eq!((unchanged.id, &unchanged.locations), (lina.id, &lina.locations));
    assert_eq!(original.id, noe.id);
    assert_eq!(original.locations, [attachments::Location::Name("明細 2".into()), association(second)]);
    assert_eq!(original.files.first().bytes()?.as_ref(), "recipient\nNoé".as_bytes());
    assert_eq!(private.locations, selected);
    assert_eq!(private.files.first().bytes()?.as_ref(), proof.bytes());
    assert_eq!(
        recipients(&edition)?,
        BTreeMap::from([("明細".into(), CollectionValue::Text("Lina".into())), ("明細 2".into(), CollectionValue::Text("Noé".into())), (alias.into(), CollectionValue::Text("Noé · Proof".into())),])
    );
    let structure = edition.structure()?;
    let catalog = structure.catalog()?;
    assert_eq!(catalog.get_deref(b"Names", structure)?.as_dict()?.get(b"EmbeddedFiles")?.as_reference()?, root);
    assert_eq!(structure.get_dictionary(root)?.get(b"Names")?.as_reference()?, entries);
    assert_eq!(catalog.get(b"OpenAction")?.as_reference()?, action);
    assert_eq!(structure.get_dictionary(action)?, indexed.structure()?.get_dictionary(action)?);
    let id = original.id.ok_or(Location::caller())?;
    let restored =
        attachments::revise(&edition, |file| (file.id == private.id).then(|| Revision { bindings: file.locations.iter().cloned().map(|location| (location, Binding::Existing(id))).collect(), .. }))?;
    let reunited = attachments::read(&restored)?;
    let [_, shared] = reunited.as_array::<2>().ok_or(Location::caller())?;
    assert_eq!((shared.id, &shared.locations), (noe.id, &noe.locations));
    Ok(())
}
