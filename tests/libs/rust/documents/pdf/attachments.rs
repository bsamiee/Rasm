use approx::assert_abs_diff_eq;
use jiff::Timestamp;
use kurbo::Rect;
use lopdf::{Object, Stream, dictionary, text_string};
use pdf_oxide::viewer::{Collection, CollectionValue};
use rasm_pdf::attachments::portfolio::{Column, Field};
use rasm_pdf::attachments::{Association, Embedding, Location, Marker, Step, add, associate, portfolio, read, remove};
use rasm_pdf::{Document, Scope};

use crate::errors::Failure;
use crate::fixtures::raw_pdf;

// --- [TESTS] ---------------------------------------------------------------------------

// --- [EMBEDDING]

#[test]
fn aliases_and_associations_share_the_unicode_file_specification() -> Result<(), Failure> {
    let document = raw_pdf([b""])?;
    let structure = document.structure()?;
    let catalog = structure.trailer.get(b"Root")?.as_reference()?;
    let page = structure.page_iter().next().ok_or_else(|| Failure::Missing(core::panic::Location::caller()))?;
    let stamp: Timestamp = "2026-10-09T10:11:12Z".parse()?;
    let payload = b"payload\0".repeat(42);
    let document = add(
        &document,
        [
            Embedding {
                filename: "資料.pdf",
                bytes: payload.clone(),
                names: &["b", "étude"],
                associated_with: &[Scope::Document, Scope::Page(0)],
                relationship: Some(b"CustomSource"),
                media_type: Some(b"application/pdf"),
                description: Some("原稿"),
                modified: Some(stamp),
                ..
            },
            Embedding { filename: "資料.pdf", bytes: b"another attachment".to_vec(), associated_with: &[Scope::Page(0)], .. },
        ],
    )?;
    let document = Document::new(document.bytes().to_vec(), None)?;
    let files = read(&document)?;
    assert_eq!(files.len(), 2);
    let attachment = &files[0];
    let file = attachment.files.first();
    let associated = |object| Location::Associated { object, path: Vec::new(), property: b"AF" };
    assert_eq!(file.name.as_deref(), Some("資料.pdf"));
    assert_eq!(file.bytes()?.as_ref(), payload);
    assert_eq!(file.media_type, Some(b"application/pdf".as_slice()));
    assert_eq!(file.modified.as_ref().map(lopdf::DateTime::as_str), Some("20261009101112Z"));
    assert_eq!(attachment.description.as_deref(), Some("原稿"));
    assert_eq!(attachment.relationship, Some(b"CustomSource".as_slice()));
    assert!(attachment.locations.contains(&Location::Name("étude".to_owned())));
    assert!(attachment.locations.contains(&associated(catalog)));
    assert!(attachment.locations.contains(&associated(page)));
    assert_eq!(files[1].locations, [associated(page)]);
    assert_eq!(files[1].files.first().bytes()?.as_ref(), b"another attachment");

    let reduced = remove(&document, |attachment| attachment.locations.contains(&Location::Name("b".to_owned())))?;
    let files = read(&reduced)?;
    assert_eq!(files.len(), 1);
    assert_eq!(files[0].locations, [associated(page)]);
    assert_eq!(files[0].files.first().bytes()?.as_ref(), b"another attachment");
    Ok(())
}

#[test]
fn repeated_default_names_preserve_every_distinct_file() -> Result<(), Failure> {
    let document = raw_pdf([b""])?;
    let file = |text: &str| Embedding { filename: "資料.csv", bytes: text.as_bytes().to_vec(), .. };
    let document = add(&document, [file("first")])?;
    let document = add(&document, [file("second"), file("third")])?;
    let files = read(&document)?;
    let contents = files.iter().map(|file| Ok((file.locations.as_slice(), file.files.first().name.as_deref(), file.files.first().bytes()?.into_owned()))).collect::<Result<Vec<_>, Failure>>()?;
    assert_eq!(contents, [
        (&[Location::Name("資料.csv".to_owned())][..], Some("資料.csv"), b"first".to_vec()),
        (&[Location::Name("資料.csv (2)".to_owned())][..], Some("資料.csv"), b"second".to_vec()),
        (&[Location::Name("資料.csv (3)".to_owned())][..], Some("資料.csv"), b"third".to_vec()),
    ]);
    Ok(())
}

// --- [ASSOCIATIONS]

#[test]
fn existing_payload_has_distinct_association_roles_without_losing_its_name() -> Result<(), Failure> {
    let document = raw_pdf([b""])?;
    let document = add(&document, [Embedding { filename: "資料.csv", bytes: b"a,b\n1,2".to_vec(), associated_with: &[Scope::Document], names: &["data"], relationship: Some(b"Data"), .. }])?;
    let (document, metadata) = document.rewrite(|structure| {
        let bytes = b"<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>".to_vec();
        let metadata = structure.try_add_object(Stream::new(dictionary! { "Type" => "Metadata", "Subtype" => "XML" }, bytes))?;
        structure.catalog_mut()?.set("Metadata", metadata);
        Ok(metadata)
    })?;
    let selected = |file: &rasm_pdf::attachments::Attachment<'_>| file.locations.contains(&Location::Name("data".to_owned()));
    let scope = Scope::Object(metadata);
    let relocated = associate(&document, [Association { scope, relationship: Some(b"Schema") }], selected)?;
    let in_scope = |file: &rasm_pdf::attachments::Attachment<'_>| file.locations.contains(&Location::Associated { object: metadata, path: Vec::new(), property: b"AF" });
    let relocated = associate(&relocated, [Association { scope, relationship: Some(b"Source") }], in_scope)?;
    let files = read(&relocated)?;
    assert_eq!(files.iter().filter_map(|file| file.relationship).collect::<Vec<_>>(), [b"Data".as_slice(), b"Source".as_slice()]);
    assert_eq!(files[1].locations, [Location::Associated { object: metadata, path: Vec::new(), property: b"AF" }]);
    let stream = |specification| -> Result<_, Failure> {
        let structure = relocated.structure()?;
        Ok(structure.get_dict_in_dict(structure.get_dictionary(specification)?, b"EF")?.get(b"UF")?.as_reference()?)
    };
    assert_eq!(stream(files[0].id.ok_or(core::panic::Location::caller())?)?, stream(files[1].id.ok_or(core::panic::Location::caller())?)?);
    let detached = associate(&relocated, [Association { scope, relationship: None }], in_scope)?;
    assert_eq!(read(&detached)?.len(), 1);
    Ok(())
}

// --- [PORTFOLIOS]

#[test]
fn a_portfolio_round_trips_custom_columns_typed_cells_and_sort_order() -> Result<(), Failure> {
    let document = raw_pdf([b""])?;
    let document = add(&document, [
        Embedding { filename: "surface.pdf", bytes: document.bytes().to_vec(), names: &["面"], .. },
        Embedding { filename: "material.csv", bytes: b"alloy,mass\n6061,42".to_vec(), .. },
    ])?;
    let mut settings = Collection::default();
    settings.initial_document = Some("面".to_owned());
    settings.view = "T".to_owned();
    settings.sort = vec![("Mass".to_owned(), false), ("Name".to_owned(), true)];
    let configured = portfolio::write(
        &document,
        &settings,
        [
            Column { key: "Name", label: "File", field: Field::Filename, .. },
            Column { key: "Mass", label: "Weight", field: Field::Number, .. },
            Column { key: "Subject", label: "Subject", field: Field::Text, editable: true, .. },
            Column { key: "Reviewed", label: "Reviewed", field: Field::Date, .. },
        ],
        [
            ("material.csv", vec![("Mass", CollectionValue::Number(42.0), Some("kg "))]),
            ("面", vec![("Subject", CollectionValue::Text("Surface 分析".to_owned()), None), ("Reviewed", CollectionValue::Date("D:20261227012700Z".to_owned()), None)]),
        ],
    )?;
    let engine = configured.engine()?;
    let collection = engine.viewer_settings()?.collection.ok_or(core::panic::Location::caller())?;
    assert_eq!(collection.view, settings.view);
    assert_eq!(collection.initial_document, settings.initial_document);
    assert_eq!(collection.sort, settings.sort);
    assert_eq!(collection.schema.iter().map(|field| (field.key.as_str(), field.subtype.as_str(), field.order, field.editable)).collect::<Vec<_>>(), [
        ("Name", "F", Some(0), false), ("Mass", "N", Some(1), false), ("Subject", "S", Some(2), true), ("Reviewed", "D", Some(3), false),
    ]);
    let stored = engine.collection_items()?;
    assert_eq!(stored[0].name, "material.csv");
    assert_eq!(stored[0].values[0].1.value, CollectionValue::Number(42.0));
    assert_eq!(stored[0].values[0].1.prefix.as_deref(), Some("kg "));
    assert_eq!(stored[1].name, "面");
    assert_eq!(stored[1].values[0].1.value, CollectionValue::Date("D:20261227012700Z".to_owned()));
    assert_eq!(stored[1].values[1].1.value, CollectionValue::Text("Surface 分析".to_owned()));
    Ok(())
}

// --- [PLACEMENTS]

#[test]
fn an_association_in_a_direct_property_dictionary_is_discovered_and_removed() -> Result<(), Failure> {
    let document = raw_pdf([b"/AF /Asset BDC EMC"])?;
    let mut structure = document.structure()?.clone();
    let page = structure.page_iter().next().ok_or_else(|| Failure::Missing(core::panic::Location::caller()))?;
    let stream = structure.try_add_object(Stream::new(dictionary! { "Type" => "EmbeddedFile" }, b"source metadata".to_vec()))?;
    let specification = dictionary! { "Type" => "Filespec", "F" => text_string("source.txt"), "AFRelationship" => "Source", "EF" => dictionary! { "F" => stream } };
    structure.get_dictionary_mut(page)?.set("Resources", dictionary! { "Properties" => dictionary! { "Asset" => dictionary! { "MCAF" => vec![Object::Dictionary(specification)], "Auxiliary" => "Preserved" } } });
    let mut bytes = Vec::new();
    structure.save_to(&mut bytes)?;
    let document = Document::new(bytes, None)?;
    let files = read(&document)?;
    assert_eq!(files.len(), 1);
    assert_eq!(files[0].locations, [Location::Associated { object: page, path: vec![Step::Key(b"Resources"), Step::Key(b"Properties"), Step::Key(b"Asset")], property: b"MCAF" }]);
    assert_eq!(files[0].files.first().bytes()?.as_ref(), b"source metadata");
    let reduced = remove(&document, |_| true)?;
    let document = reduced.structure()?;
    let resources = document.get_dict_in_dict(document.get_dictionary(page)?, b"Resources")?;
    let properties = document.get_dict_in_dict(resources, b"Properties")?;
    assert_eq!(document.get_dict_in_dict(properties, b"Asset")?.get(b"Auxiliary")?.as_name()?, b"Preserved");
    assert!(!document.has_object(stream));
    Ok(())
}

#[test]
fn authored_attachment_annotation_places_the_same_file_on_a_page() -> Result<(), Failure> {
    let document = raw_pdf([b""])?;
    let page = document.structure()?.page_iter().next().ok_or_else(|| Failure::Missing(core::panic::Location::caller()))?;
    let added = add(
        &document,
        [Embedding {
            filename: "physical-sample.txt",
            bytes: b"notes".to_vec(),
            names: &["notes"],
            annotations: &[Marker { page: 0, area: Rect::new(10.0, 20.0, 30.0, 40.0), icon: Some(b"Paperclip"), .. }],
            ..
        }],
    )?;
    let files = read(&added)?;
    assert_eq!(files.len(), 1);
    assert_eq!(files[0].locations, [Location::Name("notes".to_owned()), Location::Annotation { page: 0, index: 0 }]);
    let structure = added.structure()?;
    let annotations = structure.get_page_annotations(page)?;
    let positions = annotations[0].get(b"Rect")?.as_array()?.iter().map(Object::as_float_f64).collect::<Result<Vec<_>, _>>()?;
    assert_abs_diff_eq!(positions.as_slice(), &[10.0, 60.0, 30.0, 80.0][..]);
    assert_eq!(annotations[0].get(b"Name")?.as_name()?, b"Paperclip");
    Ok(())
}

#[test]
fn removing_a_tagged_attachment_detaches_the_object_reference_and_parent_entry() -> Result<(), Failure> {
    let document = raw_pdf([b""])?;
    let mut structure = document.structure()?.clone();
    let page = structure.page_iter().next().ok_or_else(|| Failure::Missing(core::panic::Location::caller()))?;
    let stream = structure.try_add_object(Stream::new(dictionary! { "Type" => "EmbeddedFile" }, b"source".to_vec()))?;
    let specification = structure.try_add_object(dictionary! { "Type" => "Filespec", "F" => text_string("source"), "EF" => dictionary! { "F" => stream } })?;
    let attachment = structure.try_add_object(dictionary! { "Subtype" => "FileAttachment", "FS" => specification, "Rect" => vec![Object::Integer(1); 4], "StructParent" => 7 })?;
    let other = structure.try_add_object(dictionary! { "Subtype" => "Text", "Rect" => vec![Object::Integer(1); 4], "StructParent" => 8 })?;
    structure.get_dictionary_mut(page)?.set("Annots", vec![Object::Reference(attachment), Object::Reference(other)]);

    let root = structure.try_new_object_id()?;
    let reference = structure.try_add_object(dictionary! { "Type" => "OBJR", "Pg" => page, "Obj" => attachment })?;
    let tag = structure.try_add_object(dictionary! {
        "Type" => "StructElem",
        "S" => "Annot",
        "P" => root,
        "Pg" => page,
        "K" => vec![Object::Reference(reference), Object::Dictionary(dictionary! { "Type" => "OBJR", "Pg" => page, "Obj" => other })],
    })?;
    let parents = structure.try_add_object(dictionary! {
        "Nums" => vec![Object::Integer(7), Object::Reference(tag), Object::Integer(8), Object::Reference(tag)],
        "Limits" => vec![Object::Integer(7), Object::Integer(8)],
    })?;
    structure.set_object(root, dictionary! {
        "Type" => "StructTreeRoot",
        "K" => tag,
        "ParentTree" => dictionary! { "Kids" => vec![Object::Reference(parents)] },
    });
    structure.catalog_mut()?.set("StructTreeRoot", root);
    let mut bytes = Vec::new();
    structure.save_to(&mut bytes)?;
    let document = Document::new(bytes, None)?;
    let reduced = remove(&document, |_| true)?;
    let structure = reduced.structure()?;
    assert!(!structure.has_object(attachment));
    assert!(!structure.has_object(stream));
    assert_eq!(structure.get_dictionary(tag)?.get(b"K")?.as_array()?[0].as_dict()?.get(b"Obj")?.as_reference()?, other);
    assert_eq!(structure.get_dict_in_dict(structure.get_dictionary(root)?, b"ParentTree")?.get(b"Nums")?.as_array()?, &[Object::Integer(8), Object::Reference(tag)]);
    Ok(())
}

#[test]
fn indexed_and_annotated_filespecs_keep_their_distinct_uses() -> Result<(), Failure> {
    let document = raw_pdf([b""])?;
    let mut structure = document.structure()?.clone();
    let page = structure.page_iter().next().ok_or_else(|| Failure::Missing(core::panic::Location::caller()))?;
    let stream = structure.try_add_object(Stream::new(dictionary! { "Type" => "EmbeddedFile" }, b"embedded".to_vec()))?;
    let specification = structure.try_add_object(dictionary! { "Type" => "Filespec", "UF" => text_string("データ"), "EF" => dictionary! { "F" => stream } })?;
    let leaf = structure.try_add_object(dictionary! { "Names" => vec![text_string("alias"), Object::Reference(specification)] })?;
    let annotations = structure.try_add_object(vec![
        dictionary! { "Subtype" => "Text", "Rect" => vec![Object::Integer(1); 4] }.into(),
        dictionary! { "Subtype" => "FileAttachment", "FS" => specification, "Rect" => vec![Object::Integer(1); 4] }.into(),
    ])?;
    structure.get_dictionary_mut(page)?.set(b"Annots", annotations);
    structure.catalog_mut()?.set(b"Names", dictionary! { "EmbeddedFiles" => dictionary! { "Kids" => vec![Object::Reference(leaf)] }, "Auxiliary" => "Preserved" });
    let mut bytes = Vec::new();
    structure.save_to(&mut bytes)?;
    let document = Document::new(bytes, None)?;
    let files = read(&document)?;
    assert_eq!(files.len(), 1);
    assert_eq!(files[0].locations, [Location::Name("alias".to_owned()), Location::Annotation { page: 0, index: 1 }]);
    assert_eq!(files[0].files.first().name.as_deref(), Some("データ"));

    let reduced = remove(&document, |_| true)?;
    assert!(read(&reduced)?.is_empty());
    let structure = reduced.structure()?;
    assert_eq!(structure.get_page_annotations(page)?.len(), 1);
    assert_eq!(structure.get_dict_in_dict(structure.catalog()?, b"Names")?.get(b"Auxiliary")?.as_name()?, b"Preserved");
    assert!(!structure.has_object(stream));
    Ok(())
}
