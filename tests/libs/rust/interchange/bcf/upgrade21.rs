use std::assert_matches;
use std::collections::BTreeSet;
use std::io::Cursor;

use enum_map::EnumMap;
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, EitherOrBoth};
use newtype_uuid::GenericUuid as _;
use rasm_bcf::{CommentUuid, Document, Extension, IfcGuid, Project, Text, Topic, Uuid, ViewSetupHint, presentation, read};
use rstest::rstest;

use crate::{Failure, Missing, PNG_1X1, text, topic_uuid, viewpoint_uuid, zip_bytes};

// --- [CONSTANTS] -----------------------------------------------------------------------

const VERSION_21: &str = r#"<?xml version="1.0" encoding="UTF-8"?><Version VersionId="2.1"/>"#;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn bcf21_archive_upgrades_project_documents_comments_viewpoints_and_missing_aspect_ratio() -> Result<(), Failure> {
    let tid = topic_uuid(0x2101);
    let vid = viewpoint_uuid(0x2102);
    let cid = Uuid::from_u128(0x2103);
    let project_xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<ProjectExtension>
  <Project ProjectId="P21"><Name>Legacy Building</Name></Project>
  <ExtensionSchema>extensions.xsd</ExtensionSchema>
</ProjectExtension>"#;
    let xsd = r#"<?xml version="1.0" encoding="UTF-8"?>
<xs:schema xmlns:xs="http://www.w3.org/2001/XMLSchema">
  <xs:simpleType name="TopicType">
    <xs:restriction base="xs:string">
      <xs:enumeration value="Issue"/>
      <xs:enumeration value="Request"/>
    </xs:restriction>
  </xs:simpleType>
  <xs:simpleType name="TopicStatus">
    <xs:restriction base="xs:string">
      <xs:enumeration value="Active"/>
    </xs:restriction>
  </xs:simpleType>
  <xs:simpleType name="UserIdType">
    <xs:restriction base="xs:string">
      <xs:enumeration value="legacy@example.com"/>
    </xs:restriction>
  </xs:simpleType>
</xs:schema>"#;
    let markup = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<Markup>
  <Header>
    <File isExternal="false">
      <Filename>arch.ifc</Filename>
      <Reference>arch.ifc</Reference>
    </File>
  </Header>
  <Topic Guid="{tid}" TopicType="Issue" TopicStatus="Active">
    <ReferenceLink>https://example.com/issue/1</ReferenceLink>
    <Title>Legacy BCF 2.1 Topic</Title>
    <Labels>Arch</Labels>
    <CreationDate>2025-05-01T09:00:00Z</CreationDate>
    <CreationAuthor>legacy@example.com</CreationAuthor>
    <DocumentReference isExternal="true">
      <ReferencedDocument>https://example.com/ext.pdf</ReferencedDocument>
      <Description>External</Description>
    </DocumentReference>
    <DocumentReference isExternal="false">
      <ReferencedDocument>../doc.pdf</ReferencedDocument>
      <Description>Internal</Description>
    </DocumentReference>
  </Topic>
  <Comment Guid="{cid}">
    <Date>2025-05-02T10:00:00Z</Date>
    <Author>legacy@example.com</Author>
    <Comment>Check clearance</Comment>
    <Viewpoint Guid="{vid}"/>
  </Comment>
  <Viewpoints Guid="{vid}">
    <Viewpoint>viewpoint.bcfv</Viewpoint>
    <Snapshot>snap.png</Snapshot>
  </Viewpoints>
</Markup>"#
    );
    let bcfv = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<VisualizationInfo Guid="{vid}">
  <PerspectiveCamera>
    <CameraViewPoint><X>0</X><Y>0</Y><Z>10</Z></CameraViewPoint>
    <CameraDirection><X>0</X><Y>0</Y><Z>-1</Z></CameraDirection>
    <CameraUpVector><X>0</X><Y>1</Y><Z>0</Z></CameraUpVector>
    <FieldOfView>60</FieldOfView>
  </PerspectiveCamera>
</VisualizationInfo>"#
    );
    let bytes = zip_bytes(&[
        ("bcf.version", VERSION_21.as_bytes()),
        ("project.bcfp", project_xml.as_bytes()),
        ("extensions.xsd", xsd.as_bytes()),
        ("doc.pdf", b"%PDF-1.4\n"),
        (&format!("{tid}/markup.bcf"), markup.as_bytes()),
        (&format!("{tid}/arch.ifc"), b"IFC"),
        (&format!("{tid}/viewpoint.bcfv"), bcfv.as_bytes()),
        (&format!("{tid}/snap.png"), PNG_1X1),
    ])?;
    let issues = read(Cursor::new(bytes))?;
    assert_eq!(AsRef::<Option<Project>>::as_ref(&issues).as_ref().map(|project| project.id.as_str()), Some("P21"));
    let extensions = AsRef::<EnumMap<Extension, IndexSet<Text>>>::as_ref(&issues);
    assert_eq!(extensions[Extension::TopicType], IndexSet::from([text("Issue")?, text("Request")?]), "namespaced XSD TopicType");
    assert_eq!(extensions[Extension::TopicStatus], IndexSet::from([text("Active")?]), "namespaced XSD TopicStatus");
    assert_eq!(extensions[Extension::User], IndexSet::from([text("legacy@example.com")?]), "namespaced XSD UserIdType");
    let docs = AsRef::<IndexMap<_, Document>>::as_ref(&issues);
    assert_eq!(docs.len(), 1, "internal ../doc.pdf promoted to Document");
    let doc = docs.values().next().ok_or(Failure::Missing(Missing::UpgradedDocument))?;
    assert_eq!(doc.filename.as_str(), "doc.pdf");
    assert_eq!(doc.content.as_ref(), b"%PDF-1.4\n");
    let topic = AsRef::<IndexMap<_, Topic>>::as_ref(&issues).get(&tid).ok_or(Failure::Missing(Missing::Topic))?;
    assert_eq!(
        topic.files.iter().map(|file| file.reference.as_ref().map(|resource| (resource.reference.as_str(), resource.content.as_deref()))).collect::<Vec<_>>(),
        vec![Some(("arch.ifc", Some(b"IFC".as_slice())))]
    );
    assert_eq!(topic.labels, IndexSet::from([text("Arch")?]));
    assert_eq!(topic.reference_links, vec![text("https://example.com/issue/1")?]);
    assert_eq!(topic.comments[&CommentUuid::from_untyped_uuid(cid)].remark, EitherOrBoth::Both(text("Check clearance")?, vid));
    assert_eq!(topic.document_references.len(), 2);
    assert!(topic.document_references.values().any(|r| matches!(&r.target, Either::Right(url) if url.as_str() == "https://example.com/ext.pdf")));
    assert!(topic.document_references.values().any(|r| matches!(r.target, Either::Left(id) if docs.contains_key(&id))));
    let vis = topic.viewpoints[&vid].visualization.as_ref().ok_or(Failure::Missing(Missing::Visualization))?;
    assert_eq!(topic.viewpoints[&vid].snapshot.as_ref().map(AsRef::<[u8]>::as_ref), Some(PNG_1X1));
    assert_eq!(vis.camera.aspect_ratio.into_inner(), 1.0, "missing BCF 2.1 AspectRatio defaults to 1.0");
    Ok(())
}

#[rstest]
#[case::omitted("", true)]
#[case::explicit_true(r#"<Visibility DefaultVisibility="true"/>"#, true)]
#[case::explicit_false(r#"<Visibility DefaultVisibility="false"/>"#, false)]
fn bcf21_view_setup_hints_preserve_default_and_category_visibility(#[case] stated: &str, #[case] expected_default: bool) -> Result<(), Failure> {
    let tid = topic_uuid(0x2110);
    let vid = viewpoint_uuid(0x2111);
    let markup = format!(
        r#"<Markup>
  <Topic Guid="{tid}" TopicType="Issue" TopicStatus="Open">
    <Title>Hints only</Title>
    <CreationDate>2025-05-01T09:00:00Z</CreationDate>
    <CreationAuthor>a@b.c</CreationAuthor>
  </Topic>
  <Viewpoints Guid="{vid}">
    <Viewpoint>view.bcfv</Viewpoint>
  </Viewpoints>
</Markup>"#
    );
    let bcfv = format!(
        r#"<VisualizationInfo xmlns="http://www.buildingsmart-tech.org/bcf/visinfo/2" Guid="{vid}">
  <Components>
    <ViewSetupHints SpacesVisible="true" OpeningsVisible="false"/>
    {stated}
  </Components>
  <PerspectiveCamera>
    <CameraViewPoint><X>0</X><Y>0</Y><Z>5</Z></CameraViewPoint>
    <CameraDirection><X>0</X><Y>0</Y><Z>-1</Z></CameraDirection>
    <CameraUpVector><X>0</X><Y>1</Y><Z>0</Z></CameraUpVector>
    <FieldOfView>60</FieldOfView>
  </PerspectiveCamera>
</VisualizationInfo>"#
    );
    let bytes = zip_bytes(&[("bcf.version", VERSION_21.as_bytes()), (&format!("{tid}/markup.bcf"), markup.as_bytes()), (&format!("{tid}/view.bcfv"), bcfv.as_bytes())])?;
    let issues = read(Cursor::new(bytes))?;
    let vis = AsRef::<IndexMap<_, Topic>>::as_ref(&issues)[&tid].viewpoints[&vid].visualization.as_ref().ok_or(Failure::Missing(Missing::Visualization))?;
    let visibility = vis.components.visibility.as_ref().ok_or(Failure::Missing(Missing::Visibility))?;
    assert_eq!(visibility.default, expected_default, "BCF 2.1 default for {stated}");
    assert_eq!(visibility.view_setup_hints, BTreeSet::from([ViewSetupHint::Spaces]));
    let wall = EitherOrBoth::Left(IfcGuid::from(Uuid::from_u128(0x0001)));
    let present = presentation(&vis.components);
    assert_eq!(present(Some(&wall), None).is_some(), expected_default, "regular component visibility");
    assert_matches!(present(Some(&wall), Some(ViewSetupHint::Spaces)), Some(_), "SpacesVisible=true must remain visible");
    assert_matches!(present(Some(&wall), Some(ViewSetupHint::Openings)), None, "OpeningsVisible=false must stay hidden");
    Ok(())
}

#[test]
fn bcf21_topic_without_optional_type_and_status_decodes_cleanly() -> Result<(), Failure> {
    let tid = topic_uuid(0x2120);
    let markup = format!(
        r#"<Markup>
  <Topic Guid="{tid}">
    <Title>Optional attrs omitted</Title>
    <CreationDate>2025-05-01T09:00:00Z</CreationDate>
    <CreationAuthor>a@b.c</CreationAuthor>
  </Topic>
</Markup>"#
    );
    let bytes = zip_bytes(&[("bcf.version", VERSION_21.as_bytes()), (&format!("{tid}/markup.bcf"), markup.as_bytes())])?;
    let issues = read(Cursor::new(bytes))?;
    let topic = &AsRef::<IndexMap<_, Topic>>::as_ref(&issues)[&tid];
    assert_eq!(topic.title.as_str(), "Optional attrs omitted");
    assert_eq!(topic.r#type, None);
    assert_eq!(topic.status, None);
    Ok(())
}
