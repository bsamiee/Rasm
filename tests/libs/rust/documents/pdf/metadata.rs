use core::assert_matches;
use core::panic::Location;

use jiff::Timestamp;
use lopdf::{Dictionary, Object, text_string};
use pdf_writer::{Name, Pdf, Ref, TextStr};
use rasm_pdf::metadata::{Step, Value, Xmp, edit, edit_fields, edit_packet, fields_at, packet_bytes, read, replace_packets};
use rasm_pdf::{Document, PdfError, Refusal, Scope};
use xmp_writer::{LangId, Namespace, RdfCollectionType, ResourceEventAction, XmpWriter};

use crate::errors::Failure;
use crate::fixtures::{RAW_SIZE, raw_pages};

// --- [VALUES] ---------------------------------------------------------------------------

const DC: &str = "http://purl.org/dc/elements/1.1/";
const RDF: &str = "http://www.w3.org/1999/02/22-rdf-syntax-ns#";
const XML: &str = "http://www.w3.org/XML/1998/namespace";

// --- [TESTS] ----------------------------------------------------------------------------

#[test]
fn document_metadata_changes_share_one_revision() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    pdf.set_version(1, 3);
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b""], |_, _| {})?;
    pdf.catalog(ids.bump()).pages(tree);
    let original = Document::new(pdf.finish(), None)?;
    let (edited, ()) = edit(&original, |metadata| {
        let mut information = Dictionary::new();
        information.set(b"Title", text_string("Bibliothèque & archives"));
        metadata.information = Some(information);
        metadata.language = Some("fr-CA".to_owned());
        metadata.display_title = Some(true);
        let mut xmp = Xmp::new(XmpWriter::new())?;
        xmp.set_localized((DC, "title"), ("x-default", "Bibliothèque & archives"))?;
        metadata.xmp = Some(xmp);
        Ok(())
    })?;
    assert!(edited.bytes().starts_with(original.bytes()));
    assert_eq!(edited.structure()?.revision_count(), original.structure()?.revision_count() + 1);
    assert_eq!(edited.engine()?.version(), (1, 4));
    let metadata = read(&edited)?;
    let info = metadata.information.ok_or(Location::caller())?;
    assert_eq!(lopdf::decode_text_string(info.get(b"Title")?)?, "Bibliothèque & archives");
    assert_eq!(metadata.language.as_deref(), Some("fr-CA"));
    assert_eq!(metadata.display_title, Some(true));
    let xmp = metadata.xmp.ok_or(Location::caller())?;
    assert_eq!(xmp.localized((DC, "title")).collect::<Vec<_>>(), [("x-default", "Bibliothèque & archives")]);
    assert_eq!(edit(&edited, |_| Ok(()))?.0.bytes(), edited.bytes());

    let (removed, ()) = edit(&edited, |fields| {
        fields.information = None;
        fields.xmp = None;
        fields.language = None;
        fields.display_title = None;
        Ok(())
    })?;
    assert!(removed.bytes().starts_with(edited.bytes()));
    let cleared = read(&removed)?;
    assert_matches!((cleared.information, cleared.xmp, cleared.language, cleared.display_title), (None, None, None, None));
    Ok(())
}

#[test]
fn localized_edit_preserves_custom_resource_and_other_subject() -> Result<(), Failure> {
    const PACKET: &[u8] = br##"<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/" xmlns:n0="urn:custom">
  <RDF xmlns="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:s="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
    <Description s:about="#other" xmlns:d="http://purl.org/dc/elements/1.1/" d:title="Other resource"/>
    <Description s:about="" xmlns:d="http://purl.org/dc/elements/1.1/">
      <d:title><Alt><li xml:lang="x-default">Before</li><li xml:lang="de">Kapitel</li></Alt></d:title>
      <n0:record s:parseType="Resource"><n0:int>42</n0:int><n0:name>Appendix</n0:name></n0:record>
    </Description>
  </RDF>
</x:xmpmeta>
<?xpacket end="w"?>"##;
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b""], |_, _| {})?;
    let stream = ids.bump();
    pdf.metadata(stream, PACKET);
    pdf.catalog(ids.bump()).pages(tree).metadata(stream).viewer_preferences().insert(Name(b"Foo")).primitive(TextStr("unrelated preference"));
    let information = ids.bump();
    pdf.document_info(information).title(TextStr("Legacy"));
    let original = Document::new(pdf.finish(), None)?;
    let (edited, ()) = edit(&original, |metadata| {
        let xmp = metadata.xmp.as_mut().ok_or_else(|| lopdf::Error::DictKey("Metadata".to_owned()))?;
        xmp.set_localized((DC, "title"), ("x-default", "Revised"))?;
        xmp.set_localized((DC, "title"), ("fr", "Chapitre"))?;
        xmp.set_text(("urn:added", "version"), "2")?;
        let mut new_properties = XmpWriter::new();
        new_properties.creator(["Marta", "Amira"]);
        xmp.merge(new_properties)?;
        metadata.display_title = Some(true);
        Ok(())
    })?;
    let metadata = read(&edited)?;
    let xmp = metadata.xmp.ok_or(Location::caller())?;
    assert_eq!(xmp.localized((DC, "title")).collect::<Vec<_>>(), [("x-default", "Revised"), ("de", "Kapitel"), ("fr", "Chapitre")]);
    assert_eq!(xmp.text(("urn:added", "version")).next(), Some(Some("2")));
    assert_eq!(xmp.text((DC, "creator")).next(), Some(None));
    let xmp = xmp.serialize()?;
    let parsed = roxmltree::Document::parse(&xmp)?;
    assert_eq!(parsed.root().children().filter_map(|child| child.pi()).filter(|pi| pi.target == "xpacket").count(), 2);
    let titles = parsed
        .descendants()
        .filter(|node| node.has_tag_name((DC, "title")))
        .flat_map(|title| title.descendants().filter(|node| node.has_tag_name((RDF, "li"))))
        .filter_map(|node| node.attribute((XML, "lang")).zip(node.text()))
        .collect::<Vec<_>>();
    assert_eq!(titles, [("x-default", "Revised"), ("de", "Kapitel"), ("fr", "Chapitre")]);
    assert!(parsed.descendants().any(|node| node.attribute((RDF, "about")) == Some("#other") && node.attribute((DC, "title")) == Some("Other resource")));
    assert!(parsed.descendants().any(|node| node.has_tag_name(("urn:custom", "int")) && node.text() == Some("42")));
    assert!(parsed.descendants().any(|node| node.has_tag_name(("urn:added", "version")) && node.text() == Some("2")));
    let creators = parsed.descendants().find(|node| node.has_tag_name((DC, "creator"))).ok_or(Location::caller())?;
    assert_eq!(creators.descendants().filter(|node| node.has_tag_name((RDF, "li"))).filter_map(|node| node.text()).collect::<Vec<_>>(), ["Marta", "Amira"]);
    assert_eq!(metadata.information.ok_or(Location::caller())?.get(b"Title")?, &text_string("Legacy"));
    let structure = edited.structure()?;
    let preferences = structure.catalog()?.get_deref(b"ViewerPreferences", structure)?.as_dict()?;
    assert_eq!(lopdf::decode_text_string(preferences.get(b"Foo")?)?, "unrelated preference");
    Ok(())
}

#[test]
fn a_refused_property_edit_keeps_the_packet_unchanged() -> Result<(), Failure> {
    let mut writer = XmpWriter::new();
    writer.title([(None, "Original title")]).creator(["Emma"]);
    let mut xmp = Xmp::new(writer)?;
    let before = xmp.serialize()?;
    assert_matches!(xmp.set_text((DC, "not:qname"), "value"), Err(PdfError::Named { refusal: Refusal::MetadataProperty, .. }));
    assert_matches!(xmp.set_text((DC, "identifier"), "bad\0value"), Err(PdfError::Named { refusal: Refusal::MetadataProperty, .. }));
    assert_matches!(xmp.set_localized((DC, "title"), ("fr", "bad\0value")), Err(PdfError::Named { refusal: Refusal::MetadataProperty, .. }));
    assert_eq!(xmp.serialize()?, before);
    Ok(())
}

#[test]
fn scoped_packets_preserve_shared_owners_and_store_supplied_bytes_exactly() -> Result<(), Failure> {
    let baseline = XmpWriter::new().finish(None);
    let changed = format!("\u{feff}{}\r\n  ", XmpWriter::new().finish(None));
    let mut pdf = Pdf::new();
    pdf.set_version(1, 4);
    let mut ids = Ref::new(1);
    let shared = ids.bump();
    let image = ids.bump();
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b"/Pixel Do", b""], |_, page| {
        page.metadata(shared);
        page.resources().x_objects().pair(Name(b"Pixel"), image);
    })?;
    pdf.image_xobject(image, &[73]).width(1).height(1).bits_per_component(8).color_space_name(Name(b"DeviceGray")).metadata(shared);
    pdf.metadata(shared, baseline.as_bytes());
    pdf.catalog(ids.bump()).pages(tree).metadata(shared);
    let image_id = (u32::try_from(image.get())?, 0);
    let original = Document::new(pdf.finish(), None)?;
    let revised = replace_packets(&original, [(Scope::Page(0), Some(changed.as_bytes())), (Scope::Object(image_id), None)])?;
    assert!(revised.bytes().starts_with(original.bytes()));
    assert_eq!(revised.structure()?.revision_count(), original.structure()?.revision_count() + 1);
    assert_eq!(packet_bytes(&revised, Scope::Document)?.as_deref(), Some(baseline.as_bytes()));
    assert_eq!(packet_bytes(&revised, Scope::Page(1))?.as_deref(), Some(baseline.as_bytes()));
    assert_eq!(packet_bytes(&revised, Scope::Page(0))?.as_deref(), Some(changed.as_bytes()));
    assert_eq!(packet_bytes(&revised, Scope::Object(image_id))?, None);
    assert_eq!(revised.structure()?.get_object(image_id)?.as_stream()?.content, [73]);

    assert_eq!(replace_packets(&revised, [(Scope::Page(0), Some(changed.as_bytes()))])?.bytes(), revised.bytes());
    assert_eq!(edit_packet(&revised, Scope::Page(0), |_| Ok(()))?.0.bytes(), revised.bytes());
    let (edited, ()) = edit_packet(&revised, Scope::Page(0), |packet| {
        packet.as_mut().ok_or_else(|| lopdf::Error::DictKey("Metadata".to_owned()))?.set_text((DC, "identifier"), "sheet-001")
    })?;
    let bytes = packet_bytes(&edited, Scope::Page(0))?.ok_or(Location::caller())?;
    assert_eq!(Xmp::parse(&bytes)?.text((DC, "identifier")).next(), Some(Some("sheet-001")));
    assert_eq!(packet_bytes(&edited, Scope::Page(1))?.as_deref(), Some(baseline.as_bytes()));
    Ok(())
}

#[test]
fn raw_packet_access_can_repair_malformed_xml_and_refuses_invalid_installations() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let broken = ids.bump();
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b""], |_, page| { page.metadata(broken); })?;
    pdf.metadata(broken, b"<bad");
    pdf.catalog(ids.bump()).pages(tree);
    let original = Document::new(pdf.finish(), None)?;
    assert_eq!(packet_bytes(&original, Scope::Page(0))?.as_deref(), Some(b"<bad".as_slice()));
    assert_matches!(edit_packet(&original, Scope::Page(0), |_| Ok(())), Err(PdfError::Xml(_)));
    let valid = XmpWriter::new().finish(None);
    assert_matches!(replace_packets(&original, [(Scope::Document, Some(valid.as_bytes())), (Scope::Page(0), Some(b"<".as_slice()))]), Err(PdfError::Xml(_)));
    assert!(packet_bytes(&original, Scope::Document)?.is_none());
    let revision = replace_packets(&original, [(Scope::Page(0), Some(valid.as_bytes()))])?;
    assert_eq!(packet_bytes(&revision, Scope::Page(0))?.as_deref(), Some(valid.as_bytes()));
    Ok(())
}

#[test]
fn rdf_shapes_preserve_lexical_forms_through_targeted_edits() -> Result<(), Failure> {
    const NS: &str = "urn:example:review";
    const RAW: &[u8] = br#"<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:r="urn:example:review">
<rdf:Description rdf:about="" r:proof="draft"><r:review rdf:parseType="Resource">
  <r:edition><rdf:Description><rdf:value xml:lang="en">First</rdf:value><r:agency rdf:resource="urn:reviewers:one" r:authority="central"/></rdf:Description></r:edition>
  <r:compact rdf:value="original" r:registry="external"/>
  <r:summary><rdf:Description r:pages="140" r:medium="screen"/></r:summary>
  <r:single rdf:parseType="Resource"><r:only>sole field</r:only></r:single>
</r:review><r:other>opaque</r:other></rdf:Description>
</rdf:RDF>"#;
    let mut xmp = Xmp::parse(RAW)?;
    let review = (NS, "review");
    let edition = (NS, "edition");
    let agency = (NS, "agency");
    let compact = (NS, "compact");
    let registry = (NS, "registry");
    let summary = (NS, "summary");
    let pages = (NS, "pages");
    let property = xmp.values(review).next().ok_or(Location::caller())?;
    let fields = property.fields().collect::<Vec<_>>();
    assert_eq!(fields.len(), 4);
    assert_eq!(fields[0].1.literal(), Some("First"));
    assert_eq!(property.at(&[Step::Field(edition), Step::Qualifier(agency)]).and_then(Value::uri), Some("urn:reviewers:one"));
    assert_eq!(fields[1].1.literal(), Some("original"));
    assert_eq!(fields[1].1.qualifiers().find(|(name, _)| *name == registry).and_then(|(_, qualifier)| qualifier.literal()), Some("external"));
    assert_eq!(fields[3].1.fields().next().and_then(|(_, field)| field.literal()), Some("sole field"));
    xmp.set_text((NS, "proof"), "accepted")?;
    xmp.write(review, &[Step::Field(edition)], |value| value.value("Second"))?;
    xmp.write(review, &[Step::Field(edition), Step::Qualifier(agency)], |value| value.uri("urn:reviewers:two"))?;
    xmp.write(review, &[Step::Field(summary), Step::Field(pages)], |value| value.value(143_i32))?;
    let before = xmp.serialize()?;
    assert_matches!(
        xmp.write(review, &[Step::Field(compact), Step::Qualifier(registry)], |value| value.uri("urn:incompatible")),
        Err(PdfError::Named { refusal: Refusal::MetadataProperty, .. })
    );
    assert_eq!(xmp.serialize()?, before);
    let parsed = roxmltree::Document::parse(&before)?;
    assert!(parsed.descendants().any(|node| node.has_tag_name((RDF, "value")) && node.text() == Some("Second") && node.attribute((XML, "lang")) == Some("en")));
    assert!(parsed.descendants().any(|node| {
        node.has_tag_name(agency) && node.attribute((RDF, "resource")) == Some("urn:reviewers:two") && node.attribute((NS, "authority")) == Some("central")
    }));
    assert!(parsed.descendants().any(|node| node.attribute(pages) == Some("143") && node.attribute((NS, "medium")) == Some("screen")));
    assert!(parsed.descendants().any(|node| node.has_tag_name((RDF, "Description")) && node.attribute((NS, "proof")) == Some("accepted")));
    assert_eq!(xmp.text((NS, "other")).next(), Some(Some("opaque")));
    Ok(())
}

#[test]
fn xmp_media_history_splice_keeps_existing_events_and_identity() -> Result<(), Failure> {
    let media = Namespace::XmpMedia.url();
    let event = Namespace::XmpResourceEvent.url();
    let history = (media, "History");
    let action = (event, "action");
    let mut writer = XmpWriter::new();
    writer.document_id("xmp.did:file").instance_id("xmp.iid:version-one").version_id("1");
    writer.history().add_event().action(ResourceEventAction::Created).software_agent("publishing system");
    let mut xmp = Xmp::new(writer)?;
    xmp.splice(history, &[], 1..1, |items| {
        let mut update = items.element().obj();
        update.element("action", Namespace::XmpResourceEvent).value(ResourceEventAction::VersionUpdated);
        update.element("instanceID", Namespace::XmpResourceEvent).value("xmp.iid:version-two");
    })?;
    xmp.write(history, &[Step::Item(1), Step::Field(action)], |value| value.value(ResourceEventAction::Saved))?;
    xmp.set_text((media, "InstanceID"), "xmp.iid:version-two")?;
    xmp.set_text((media, "VersionID"), "2")?;
    let (kind, items) = xmp.values(history).next().and_then(Value::array).ok_or(Location::caller())?;
    assert!(matches!(kind, RdfCollectionType::Seq));
    let actions = items.filter_map(|item| item.fields().find(|(name, _)| *name == action).and_then(|(_, action)| action.literal())).collect::<Vec<_>>();
    assert_eq!(actions, ["created", "saved"]);
    assert_eq!(xmp.text((media, "DocumentID")).next(), Some(Some("xmp.did:file")));
    assert_eq!(xmp.text((media, "InstanceID")).next(), Some(Some("xmp.iid:version-two")));
    assert_eq!(xmp.text((media, "VersionID")).next(), Some(Some("2")));
    let before = xmp.serialize()?;
    assert_matches!(xmp.splice(history, &[], 3..3, |_| {}), Err(PdfError::Named { refusal: Refusal::MetadataProperty, .. }));
    assert_eq!(xmp.serialize()?, before);
    Ok(())
}

#[test]
fn part_metadata_is_readable_for_removal_but_cannot_be_added_to_a_typeless_part() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    pdf.set_version(2, 0);
    let mut ids = Ref::new(1);
    let part = ids.bump();
    let root = ids.bump();
    let stream = ids.bump();
    let packet = XmpWriter::new().finish(None);
    pdf.metadata(stream, packet.as_bytes());
    let (tree, [page]) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b""], |_, page| {
        page.pair(Name(b"DPart"), part);
    })?;
    pdf.indirect(part).dict().pair(Name(b"Parent"), root).pair(Name(b"Start"), page).pair(Name(b"Metadata"), stream);
    pdf.indirect(root).dict().pair(Name(b"DPartRootNode"), part);
    pdf.catalog(ids.bump()).pages(tree).pair(Name(b"DPartRoot"), root);
    let document = Document::new(pdf.finish(), None)?;
    let scope = Scope::Object((u32::try_from(part.get())?, 0));
    assert_eq!(packet_bytes(&document, scope)?.as_deref(), Some(packet.as_bytes()));
    let clean = replace_packets(&document, [(scope, None)])?;
    assert!(packet_bytes(&clean, scope)?.is_none());
    assert_matches!(replace_packets(&clean, [(scope, Some(packet.as_bytes()))]), Err(PdfError::Named { refusal: Refusal::MetadataProperty, .. }));
    Ok(())
}

#[test]
fn localized_merges_retain_qualifiers_and_unmentioned_languages() -> Result<(), Failure> {
    let mut packet = Xmp::parse(br#"<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:q="urn:review">
<rdf:Description rdf:about="">
  <dc:title><rdf:Alt>
    <rdf:li xml:lang="de">Kapitel</rdf:li>
    <rdf:li rdf:parseType="Resource"><rdf:value xml:lang="fr-CA">Avant</rdf:value><q:source>proof</q:source></rdf:li>
  </rdf:Alt></dc:title>
  <dc:description xml:lang="it">Indice</dc:description>
</rdf:Description></rdf:RDF>"#)?;
    let title = (DC, "title");
    let summary = (DC, "description");
    let mut writer = XmpWriter::new();
    writer.title([(Some(LangId("FR-ca")), "Après"), (None, "Chapter")]);
    packet.merge(writer)?;
    packet.set_localized(summary, ("es", "Índice"))?;
    packet.write(summary, &[], |value| {
        let mut translations = value.array(RdfCollectionType::Alt);
        translations.element_with_attrs([("xml:lang", "es")]).qualified(|text| text.value("Sumario")).qualifier("source", Namespace::DublinCore).value("catalog");
    })?;
    packet.write(title, &[Step::Language("DE")], |value| value.value("Abschnitt"))?;
    assert_eq!(packet.localized(title).collect::<Vec<_>>(), [("x-default", "Chapter"), ("de", "Abschnitt"), ("fr-CA", "Après")]);
    assert_eq!(packet.localized(summary).collect::<Vec<_>>(), [("it", "Indice"), ("es", "Sumario")]);
    let spanish = packet.values(summary).next().ok_or(Location::caller())?;
    assert_eq!(spanish.at(&[Step::Language("es"), Step::Qualifier((DC, "source"))]).and_then(Value::literal), Some("catalog"));
    let serialized = packet.serialize()?;
    let parsed = roxmltree::Document::parse(&serialized)?;
    let revised = parsed.descendants().find(|node| node.attribute((XML, "lang")) == Some("fr-CA")).ok_or(Location::caller())?;
    assert_eq!(revised.text(), Some("Après"));
    assert_eq!(revised.next_sibling_element().and_then(|node| node.text()), Some("proof"));
    Ok(())
}

#[test]
fn scoped_private_fields_edit_one_owner_without_flattening_shared_native_data() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let shared = ids.bump();
    let image = ids.bump();
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b"/Pixel Do", b""], |_, page| {
        page.pair(Name(b"PieceInfo"), shared);
        page.resources().x_objects().pair(Name(b"Pixel"), image);
    })?;
    pdf.indirect(shared).dict().insert(Name(b"Review")).dict().pair(Name(b"Series"), 8)
        .insert(Name(b"Private")).dict().pair(Name(b"Scale"), 5).pair(Name(b"Checked"), true);
    pdf.image_xobject(image, &[88]).width(1).height(1).bits_per_component(8).color_space_name(Name(b"DeviceGray")).pair(Name(b"PieceInfo"), shared);
    pdf.catalog(ids.bump()).pages(tree).pair(Name(b"PieceInfo"), shared);
    let original = Document::new(pdf.finish(), None)?;
    let scope = Scope::Object((u32::try_from(image.get())?, 0));
    let now: Timestamp = "2026-12-26T11:32:00Z".parse()?;
    let (edited, ()) = edit_fields(&original, scope, b"Review", now, |fields| {
        fields.get_or_insert_default().set(b"Scale", 9);
        Ok(())
    })?;
    let data = fields_at(&edited, scope, b"Review")?.ok_or(Location::caller())?;
    assert_eq!(data.get(b"Scale")?, &Object::Integer(9));
    assert_eq!(data.get(b"Checked")?, &Object::Boolean(true));
    [Scope::Page(0), Scope::Page(1), Scope::Document].into_iter().try_for_each(|owner| {
        assert_eq!(fields_at(&edited, owner, b"Review")?.ok_or(Location::caller())?.get(b"Scale")?, &Object::Integer(5));
        Ok::<_, Failure>(())
    })?;
    let stream = edited.structure()?.get_object(scope.resolve(&edited)?)?.as_stream()?;
    assert_eq!(stream.content, [88]);
    let review = stream.dict.get(b"PieceInfo")?.as_dict()?.get(b"Review")?.as_dict()?;
    assert_eq!(review.get(b"Series")?, &Object::Integer(8));
    assert_eq!(review.get(b"LastModified")?.as_str()?, b"D:20261226113200Z");
    assert_eq!(edit_fields(&edited, scope, b"Review", now, |_| Ok(()))?.0.bytes(), edited.bytes());
    let (cleared, ()) = edit_fields(&edited, scope, b"Review", now, |fields| {
        *fields = None;
        Ok(())
    })?;
    assert!(fields_at(&cleared, scope, b"Review")?.is_none());
    let image_data = cleared.structure()?.get_object(scope.resolve(&cleared)?)?.as_stream()?;
    assert_eq!(image_data.dict.get(b"PieceInfo")?.as_dict()?.get(b"Review")?.as_dict()?.get(b"Series")?, &Object::Integer(8));
    Ok(())
}

#[test]
fn malformed_packet_storage_cannot_be_overwritten_silently() -> Result<(), Failure> {
    let mut pdf = Pdf::new();
    let mut ids = Ref::new(1);
    let (tree, _) = raw_pages(&mut pdf, &mut ids, RAW_SIZE, [b""], |_, page| {
        page.pair(Name(b"Metadata"), 17);
    })?;
    pdf.catalog(ids.bump()).pages(tree);
    let document = Document::new(pdf.finish(), None)?;
    let new = XmpWriter::new().finish(None);
    assert_matches!(replace_packets(&document, [(Scope::Page(0), Some(new.as_bytes()))]), Err(PdfError::Structure(_)));
    Ok(())
}
