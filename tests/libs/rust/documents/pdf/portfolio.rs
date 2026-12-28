use core::assert_matches;
use core::panic::Location;

use jiff::Timestamp;
use lopdf::{Object, Stream, dictionary, text_string};
use pdf_oxide::viewer::{Collection, CollectionValue};
use rasm_pdf::attachments::portfolio::{self, Column, Field};
use rasm_pdf::attachments::{self, Association, Replacement, Revision};
use rasm_pdf::{Document, PdfError, Scope};
use rstest::rstest;

use crate::errors::Failure;
use crate::fixtures::raw_pdf;

// --- [FIXTURES] ------------------------------------------------------------------------

fn embedded_navigation(alias: &str) -> Result<(Document, [lopdf::ObjectId; 3]), Failure> {
    let original = raw_pdf([b""])?;
    let child = attachments::add(&original, [attachments::Embedding { filename: "Details.pdf", bytes: original.bytes().to_vec(), names: &[alias], .. }])?;
    let with_file = attachments::add(&original, [attachments::Embedding { filename: "Annex.pdf", bytes: child.bytes().to_vec(), names: &[alias, "alternate"], .. }])?;
    Ok(with_file.rewrite(|structure| {
        let page = structure.page_iter().next().ok_or(PdfError::Page { index: 0, count: 0 })?;
        let nested = dictionary! { "R" => "C", "N" => text_string(alias) };
        let shared = structure.try_add_object(dictionary! { "R" => "C", "N" => text_string(alias), "T" => nested })?;
        let fallback = dictionary! { "S" => "URI", "URI" => text_string("https://example.com/contents") };
        let target = vec![Object::Integer(0), Object::from("Fit")];
        let mut action = dictionary! { "S" => "GoToE", "D" => target, "T" => shared, "Next" => fallback };
        let rectangle = [0_i64, 0, 10, 10].map(Object::Integer).to_vec();
        let annotation = |action| dictionary! { "Type" => "Annot", "Subtype" => "Link", "P" => page, "Rect" => rectangle.clone(), "A" => action };
        let local = structure.try_add_object(annotation(action.clone()))?;
        action.set(b"F", text_string("External.pdf"));
        let external = structure.try_add_object(annotation(action))?;
        structure.get_dictionary_mut(page)?.set(b"Annots", vec![Object::Reference(local), Object::Reference(external)]);
        structure.catalog_mut()?.set(b"Collection", dictionary! { "D" => text_string(alias), "View" => "D" });
        Ok([local, external, shared])
    })?)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn nested_collection_keeps_independent_row_edits_and_appends_column_order() -> Result<(), Failure> {
    let (document, (list, folder)) = raw_pdf([b""])?.rewrite(|structure| {
        let stream = structure.try_add_object(Stream::new(dictionary! { "Type" => "EmbeddedFile" }, b"measurements".to_vec()))?;
        let values = structure.try_add_object(dictionary! { "Existing" => text_string("Retained") })?;
        let file = dictionary! { "Type" => "Filespec", "F" => text_string("entries.csv"), "EF" => dictionary! { "F" => stream }, "CI" => values };
        let shared = structure.try_add_object(file.clone())?;
        let list = structure.try_add_object(vec![
            text_string("inline"), Object::Dictionary(file), text_string("mirror"), Object::Reference(shared), text_string("original"), Object::Reference(shared),
        ])?;
        let leaf = structure.try_add_object(dictionary! { "Names" => list, "Limits" => vec![text_string("inline"), text_string("original")] })?;
        let root = structure.try_add_object(dictionary! { "Kids" => vec![Object::Reference(leaf)] })?;
        let schema = structure.try_add_object(dictionary! { "Existing" => dictionary! { "N" => text_string("Existing column"), "Subtype" => "S", "O" => 5_i64 } })?;
        let folder = structure.try_add_object(dictionary! { "Type" => "Folder", "ID" => 0_i64, "Name" => text_string("Project") })?;
        let collection = structure.try_add_object(dictionary! { "Schema" => schema, "Folders" => folder })?;
        let names = structure.try_add_object(dictionary! { "EmbeddedFiles" => root })?;
        structure.version = "2.0".to_owned();
        let catalog = structure.catalog_mut()?;
        catalog.set(b"Names", names);
        catalog.set(b"Collection", collection);
        Ok((list, folder))
    })?;
    let mut settings = Collection::default();
    settings.initial_document = Some("inline".to_owned());
    let updated = portfolio::write(
        &document,
        &settings,
        [Column { key: "Label", label: "Label", field: Field::Text, .. }, Column { key: "Mass", label: "Mass", field: Field::Number, .. }],
        [
            ("inline", [("Label", CollectionValue::Text("Inline".to_owned()), None)]),
            ("inline", [("Mass", CollectionValue::Number(5.0), Some("kg "))]),
            ("original", [("Label", CollectionValue::Text("Shared".to_owned()), None)]),
            ("mirror", [("Mass", CollectionValue::Number(8.0), Some("kg "))]),
        ],
    )?;
    let engine = updated.engine()?;
    let settings = engine.viewer_settings()?.collection.ok_or(Location::caller())?;
    assert_eq!(settings.initial_document.as_deref(), Some("inline"));
    assert_eq!(settings.schema.iter().map(|column| (column.key.as_str(), column.order)).collect::<Vec<_>>(), [("Existing", Some(5)), ("Label", Some(6)), ("Mass", Some(7))]);
    let items = engine.collection_items()?;
    let row = |name| items.iter().find(|item| item.name == name).map(|item| &item.values).ok_or(Location::caller());
    let inline = row("inline")?;
    assert_eq!(inline.iter().map(|(key, cell)| (key.as_str(), cell.value.clone(), cell.prefix.as_deref())).collect::<Vec<_>>(), [
        ("Existing", CollectionValue::Text("Retained".to_owned()), None),
        ("Label", CollectionValue::Text("Inline".to_owned()), None),
        ("Mass", CollectionValue::Number(5.0), Some("kg ")),
    ]);
    assert_eq!(row("mirror")?, row("original")?);
    assert_eq!(row("original")?.last().map(|(_, cell)| &cell.value), Some(&CollectionValue::Number(8.0)));
    let structure = updated.structure()?;
    let collection = structure.catalog()?.get_deref(b"Collection", structure)?.as_dict()?;
    assert_eq!(collection.get(b"Folders")?.as_reference()?, folder);
    let [_, _, _, mirror, _, original] = structure.get_object(list)?.as_array()?.as_array::<6>().ok_or(Location::caller())?;
    assert_eq!(mirror.as_reference()?, original.as_reference()?);
    Ok(())
}

#[test]
fn collection_text_selection_refuses_distinct_raw_keys_that_decode_to_the_same_name() -> Result<(), Failure> {
    let (document, ()) = raw_pdf([b""])?.rewrite(|structure| {
        let file = |structure: &mut lopdf::Document, payload: &[u8]| {
            let stream = structure.try_add_object(Stream::new(dictionary! { "Type" => "EmbeddedFile" }, payload.to_vec()))?;
            structure.try_add_object(dictionary! { "Type" => "Filespec", "F" => text_string("A"), "EF" => dictionary! { "F" => stream } })
        };
        let first = file(structure, b"first")?;
        let second = file(structure, b"second")?;
        let values = vec![text_string("A"), first.into(), Object::string_literal([0xfe, 0xff, 0, b'A'].as_slice()), second.into()];
        structure.catalog_mut()?.set(b"Names", dictionary! { "EmbeddedFiles" => dictionary! { "Names" => values } });
        Ok(())
    })?;
    let mut settings = Collection::default();
    settings.initial_document = Some("A".to_owned());
    let columns = [Column { key: "Label", label: "Label", field: Field::Text, .. }];
    let values = [("A", [("Label", CollectionValue::Text("Changed".to_owned()), None)])];
    assert_matches!(portfolio::write(&document, &settings, columns, values), Err(PdfError::Structure(lopdf::Error::DictKey(_))));
    let held = attachments::read(&document)?;
    assert_eq!(held.iter().map(|file| file.files.first().bytes().map(|bytes| bytes.into_owned())).collect::<Result<Vec<_>, _>>()?, [b"first".to_vec(), b"second".to_vec()]);
    Ok(())
}

#[test]
fn detaching_one_scope_identity_preserves_other_specs_that_share_a_payload() -> Result<(), Failure> {
    let (document, [first, second]) = raw_pdf([b""])?.rewrite(|structure| {
        let stream = structure.try_add_object(Stream::new(dictionary! { "Type" => "EmbeddedFile" }, b"shared".to_vec()))?;
        let file = dictionary! { "Type" => "Filespec", "F" => text_string("measurements"), "EF" => dictionary! { "F" => stream }, "AFRelationship" => "Data" };
        let first = structure.try_add_object(file.clone())?;
        let second = structure.try_add_object(file)?;
        structure.catalog_mut()?.set(b"AF", vec![Object::Reference(first), Object::Reference(second)]);
        Ok([first, second])
    })?;
    let detached = attachments::associate(&document, [Association { scope: Scope::Document, relationship: None }], |file| file.id == Some(first))?;
    let remaining = attachments::read(&detached)?;
    let [file] = remaining.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(file.id, Some(second));
    assert_eq!(file.files.first().bytes()?.as_ref(), b"shared");
    Ok(())
}

#[test]
fn replacement_moves_only_the_selected_stream_variant_and_its_aliases() -> Result<(), Failure> {
    let (document, [main, other, standard, legacy]) = raw_pdf([b""])?.rewrite(|structure| {
        let params = dictionary! { "Size" => 8_i64, "ModDate" => text_string("D:20260101000000Z"), "CheckSum" => Object::string_literal(b"\xc0\x0f\x0c\x46\x75\xb9\x1f\xb8\xb9\x18\xe4\x07\x9a\x0b\x1b\xac") };
        let standard = structure.try_add_object(Stream::new(dictionary! { "Type" => "EmbeddedFile", "Subtype" => "text/plain", "Params" => params }, b"standard".to_vec()))?;
        let legacy = structure.try_add_object(Stream::new(dictionary! { "Type" => "EmbeddedFile" }, b"legacy".to_vec()))?;
        let main = structure.try_add_object(dictionary! {
            "Type" => "Filespec", "UF" => text_string("原本.txt"), "F" => text_string("Fallback.txt"), "Unix" => text_string("legacy.txt"),
            "EF" => dictionary! { "UF" => standard, "F" => standard, "Unix" => legacy },
        })?;
        let other = structure.try_add_object(dictionary! { "Type" => "Filespec", "F" => text_string("Other.txt"), "EF" => dictionary! { "F" => standard } })?;
        let names = vec![text_string("main"), main.into(), text_string("other"), other.into()];
        structure.catalog_mut()?.set(b"Names", dictionary! { "EmbeddedFiles" => dictionary! { "Names" => names } });
        Ok([main, other, standard, legacy])
    })?;
    let files = attachments::read(&document)?;
    let [first, second] = files.as_array::<2>().ok_or(Location::caller())?;
    assert_eq!([first.id, second.id], [Some(main), Some(other)]);
    let variants = first.files.iter().map(|file| Ok::<_, PdfError>((file.name.as_deref(), file.bytes()?.into_owned()))).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(variants, [(Some("原本.txt"), b"standard".to_vec()), (Some("legacy.txt"), b"legacy".to_vec())]);
    assert_eq!(second.files.first().bytes()?.as_ref(), b"standard");
    let revised_content = br#"{"material":"6061"}"#;
    let modified: Timestamp = "2026-12-28T00:10:00Z".parse()?;
    let rewritten = attachments::revise(&document, |file| (file.id == Some(main)).then(|| Revision {
        filename: Some("改訂.json"),
        payload: Some(Replacement { bytes: revised_content.to_vec(), media_type: Some(b"application/json"), modified: Some(modified), .. }),
        ..
    }))?;
    let files = attachments::read(&rewritten)?;
    let [first, second] = files.as_array::<2>().ok_or(Location::caller())?;
    let replaced = first.files.first();
    assert_eq!(replaced.bytes()?.as_ref(), revised_content);
    assert_eq!(replaced.name.as_deref(), Some("改訂.json"));
    assert_eq!(replaced.media_type, Some(b"application/json".as_slice()));
    assert_eq!(replaced.size, Some(revised_content.len()));
    assert_eq!(replaced.modified.as_ref().map(lopdf::DateTime::as_str), Some("20261228001000Z"));
    assert_eq!(first.files.get(1).ok_or(Location::caller())?.bytes()?.as_ref(), b"legacy");
    assert_eq!(second.files.first().bytes()?.as_ref(), b"standard");
    let structure = rewritten.structure()?;
    let main_streams = structure.get_dictionary(main)?.get_deref(b"EF", structure)?.as_dict()?;
    assert_ne!(main_streams.get(b"UF")?.as_reference()?, standard);
    assert_eq!(main_streams.get(b"UF")?.as_reference()?, main_streams.get(b"F")?.as_reference()?);
    assert_eq!(main_streams.get(b"Unix")?.as_reference()?, legacy);
    let stream = main_streams.get_deref(b"UF", structure)?.as_stream()?;
    assert!(!stream.dict.get_deref(b"Params", structure)?.as_dict()?.has(b"CheckSum"));
    Ok(())
}

#[test]
fn renaming_and_unlinking_a_portfolio_alias_repairs_every_local_action_hop() -> Result<(), Failure> {
    let original = "Résumé";
    let assigned = "Résumé final";
    let (document, [local, external, shared]) = embedded_navigation(original)?;
    let (document, ()) = document.rewrite(|structure| {
        let annotation = structure.get_dictionary_mut(local)?;
        let mut action = annotation.get(b"A")?.as_dict()?.clone();
        action.set(b"Next", action.clone());
        annotation.set(b"A", action);
        Ok(())
    })?;
    let aliases = [(original, Some(assigned))];
    let renamed = attachments::revise(&document, |_| Some(Revision { aliases: &aliases, .. }))?;
    let structure = renamed.structure()?;
    let collection = structure.catalog()?.get_deref(b"Collection", structure)?.as_dict()?;
    let top = structure.get_dictionary(local)?.get_deref(b"A", structure)?.as_dict()?;
    let next = top.get_deref(b"Next", structure)?.as_dict()?;
    let expected = text_string(assigned);
    assert_eq!(collection.get_deref(b"D", structure)?.as_str()?, expected.as_str()?);
    [top, next].into_iter().try_for_each(|action| {
        let first = action.get_deref(b"T", structure)?.as_dict()?;
        assert_eq!(first.get_deref(b"N", structure)?.as_str()?, expected.as_str()?);
        let child = first.get_deref(b"T", structure)?.as_dict()?;
        assert_eq!(lopdf::decode_text_string(child.get(b"N")?)?, original);
        Ok::<_, Failure>(())
    })?;
    let external_action = structure.get_dictionary(external)?.get_deref(b"A", structure)?.as_dict()?;
    assert_eq!(external_action.get(b"T")?.as_reference()?, shared);
    assert_eq!(lopdf::decode_text_string(structure.get_dictionary(shared)?.get(b"N")?)?, original);

    let aliases = [(assigned, None)];
    let unlinked = attachments::revise(&renamed, |_| Some(Revision { aliases: &aliases, .. }))?;
    let structure = unlinked.structure()?;
    let collection = structure.catalog()?.get_deref(b"Collection", structure)?.as_dict()?;
    assert!(!collection.has(b"D"));
    let action = structure.get_dictionary(local)?.get_deref(b"A", structure)?.as_dict()?;
    assert_eq!(action.get(b"S")?.as_name()?, b"URI");
    let files = attachments::read(&unlinked)?;
    let [file] = files.as_array::<1>().ok_or(Location::caller())?;
    assert_eq!(file.locations, [attachments::Location::Name("alternate".to_owned())]);
    Ok(())
}

#[rstest]
#[case::direct_successor(false)]
#[case::indirect_removed_action_before_successor(true)]
fn removing_the_initial_attachment_prunes_only_its_local_embedded_action(#[case] chained: bool) -> Result<(), Failure> {
    let alias = "Résumé";
    let (document, [local, external, shared]) = embedded_navigation(alias)?;
    let document = match chained {
        true => document.rewrite(|structure| {
            let mut action = structure.get_dictionary(local)?.get(b"A")?.as_dict()?.clone();
            let fallback = action.remove(b"Next").ok_or_else(|| lopdf::Error::DictKey("Next".to_owned()))?;
            let removed = structure.try_add_object(action.clone())?;
            action.set(b"Next", vec![Object::Reference(removed), fallback]);
            structure.get_dictionary_mut(local)?.set(b"A", action);
            Ok(())
        })?.0,
        false => document,
    };
    let removed = attachments::remove(&document, |_| true)?;
    assert!(attachments::read(&removed)?.is_empty());
    let structure = removed.structure()?;
    assert!(!structure.catalog()?.get_deref(b"Collection", structure)?.as_dict()?.has(b"D"));
    let action = |id| structure.get_dictionary(id)?.get_deref(b"A", structure)?.as_dict();
    assert_eq!(action(local)?.get(b"S")?.as_name()?, b"URI");
    assert_eq!(action(external)?.get(b"S")?.as_name()?, b"GoToE");
    assert_eq!(action(external)?.get(b"T")?.as_reference()?, shared);
    assert_eq!(lopdf::decode_text_string(structure.get_dictionary(shared)?.get(b"N")?)?, alias);
    Ok(())
}
