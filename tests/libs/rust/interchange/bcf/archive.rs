use core::f64::consts::PI;
use std::assert_matches;
use std::collections::BTreeSet;
use std::io::Cursor;

use color::{AlphaColor, Srgb};
use enum_map::EnumMap;
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, EitherOrBoth};
use jiff::civil;
use nalgebra::{Isometry3, Point3, Translation3, Unit, UnitQuaternion, Vector3};
use newtype_uuid::GenericUuid as _;
use nonempty_collections::nev;
use proptest::prelude::*;
use proptest::property_test;
use rasm_bcf::{
    Alphabet, AspectRatio, BcfError, BimSnippet, Bitmap, Camera, ClippingPlane, Coloring, Comment, CommentUuid, Component, Components, Constraint, DateTime, Document, DocumentReference,
    DocumentReferenceUuid, Extension, File, Guid, IfcGuid, Issues, Line, Project, Projection, Resource, Text, Topic, Uuid, ViewSetupHint, Viewpoint, Visibility, Visualization, read, write,
};
use rasm_drawing::PositiveLength;
use rstest::rstest;
use similar_asserts::assert_eq as diff_eq;
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::{
    Failure, Missing, doc_uuid, doc_with, extension_map, jpeg_image, minimal_camera, ortho_camera, png_image, read_zip_text, sample_issues, sample_topic, sample_viewpoint, text, timestamp,
    topic_uuid, viewpoint_uuid, zip_bytes,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const VERSION_3: &str = r#"<?xml version="1.0" encoding="UTF-8"?><Version VersionId="3.0"/>"#;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn bcf3_write_then_read_is_idempotent_on_second_pass() -> Result<(), Failure> {
    let tid1 = topic_uuid(0x1001);
    let tid2 = topic_uuid(0x1002);
    let vid1 = viewpoint_uuid(0x2001);
    let vid2 = viewpoint_uuid(0x2002);
    let cid1 = CommentUuid::from_untyped_uuid(Uuid::from_u128(0x3001));
    let cid2 = CommentUuid::from_untyped_uuid(Uuid::from_u128(0x3002));
    let cid3 = CommentUuid::from_untyped_uuid(Uuid::from_u128(0x3003));
    let did = doc_uuid(0x4001);
    let drid1 = DocumentReferenceUuid::from_untyped_uuid(Uuid::from_u128(0x5001));
    let drid2 = DocumentReferenceUuid::from_untyped_uuid(Uuid::from_u128(0x5002));
    let wall = IfcGuid::from(Uuid::from_u128(0x9808_FCDB_DC18_478E_A217_628E_E83D_5551));
    let slab = IfcGuid::from(Uuid::from_u128(0x0102_0304_0506_0708_090A_0B0C_0D0E_0F10));
    let vis = Visualization {
        components: Components {
            selection: vec![Component { originating_system: Some(text("Revit")?), reference: EitherOrBoth::Both(wall, text("wall-42")?) }],
            visibility: Some(Visibility {
                default: true,
                view_setup_hints: [ViewSetupHint::Spaces, ViewSetupHint::Openings].into_iter().collect(),
                exceptions: vec![Component { originating_system: None, reference: EitherOrBoth::Left(slab) }],
            }),
            coloring: vec![
                Coloring { color: AlphaColor::<Srgb>::from_rgb8(0x12, 0x34, 0x56), components: nev![Component { originating_system: None, reference: EitherOrBoth::Left(wall) }] },
                Coloring { color: AlphaColor::<Srgb>::from_rgba8(0xAA, 0xBB, 0xCC, 0x80), components: nev![Component { originating_system: None, reference: EitherOrBoth::Right(text("tool-9")?) }] },
            ],
        },
        camera: minimal_camera()?,
        lines: vec![Line { start: Point3::new(0.0, 0.0, 0.0), end: Point3::new(1.0, 2.0, 3.0) }],
        clipping_planes: vec![ClippingPlane { location: Point3::new(0.0, 0.0, 5.0), direction: Unit::new_normalize(Vector3::new(0.0, 0.0, -1.0)) }],
        bitmaps: vec![Bitmap {
            image: jpeg_image()?,
            placement: Isometry3::from_parts(Translation3::from(Point3::new(2.0, 3.0, 4.0).coords), UnitQuaternion::identity()),
            height: PositiveLength::try_new(Length::new::<meter>(2.5))?,
        }],
    };
    let topic1 = Topic {
        files: vec![
            File {
                ifc_project: Some(wall),
                ifc_spatial_structure_element: Some(slab),
                filename: Some(text("model.ifc")?),
                date: Some(timestamp("2026-01-01T00:00:00Z")?),
                reference: Some(Resource { reference: text("https://example.com/model.ifc")?, content: None }),
            },
            File {
                ifc_project: None,
                ifc_spatial_structure_element: None,
                filename: Some(text("local.ifc")?),
                date: Some(Either::Right(civil::date(2026, 2, 10).at(8, 15, 0, 0))),
                reference: Some(Resource { reference: text("local.ifc")?, content: Some(b"ISO-10303-21;".to_vec().into_boxed_slice()) }),
            },
        ],
        server_assigned_id: Some(text("ISSUE-42")?),
        reference_links: vec![text("https://tracker.example.com/42")?],
        priority: Some(text("High")?),
        index: Some(7),
        labels: IndexSet::from([text("Structural")?, text("MEP")?]),
        modified_date: Some(timestamp("2026-03-16T11:00:00Z")?),
        modified_author: Some(text("lead@example.com")?),
        due_date: Some(Either::Right(civil::date(2026, 4, 1).at(0, 0, 0, 0))),
        assigned_to: Some(text("engineer@example.com")?),
        stage: Some(text("DD")?),
        description: Some(text("Duct intersects primary beam.")?),
        bim_snippet: Some(BimSnippet {
            snippet_type: text("IFC")?,
            reference: Resource { reference: text("snippet.ifc")?, content: Some(b"SNIPPET".to_vec().into_boxed_slice()) },
            reference_schema: text("https://standards.buildingsmart.org/IFC/RELEASE/IFC4X3")?,
        }),
        document_references: IndexMap::from([
            (drid1, DocumentReference { target: Either::Left(did), description: Some(text("Attached spec")?) }),
            (drid2, DocumentReference { target: Either::Right(text("https://example.com/spec.pdf")?), description: None }),
        ]),
        related_topics: IndexSet::from([tid2]),
        comments: IndexMap::from([
            (
                cid1,
                Comment {
                    date: timestamp("2026-03-15T12:00:00Z")?,
                    author: text("a@example.com")?,
                    remark: EitherOrBoth::Both(text("See camera")?, vid1),
                    modified_date: Some(timestamp("2026-03-15T12:30:00Z")?),
                    modified_author: Some(text("b@example.com")?),
                },
            ),
            (cid2, Comment { date: timestamp("2026-03-15T13:00:00Z")?, author: text("b@example.com")?, remark: EitherOrBoth::Left(text("Text only")?), modified_date: None, modified_author: None }),
            (cid3, Comment { date: timestamp("2026-03-15T14:00:00Z")?, author: text("c@example.com")?, remark: EitherOrBoth::Right(vid2), modified_date: None, modified_author: None }),
        ]),
        viewpoints: IndexMap::from([(vid1, Viewpoint { visualization: Some(vis), snapshot: Some(png_image()?) }), (vid2, sample_viewpoint(ortho_camera()?)?)]),
        ..sample_topic("Beam clash")?
    };
    let topic2 = sample_topic("Related check")?;
    let original = Issues::new(
        Some(Project { id: text("PRJ-100")?, name: Some(text("Bridge")?) }),
        extension_map()?,
        IndexMap::from([(did, doc_with("spec.pdf", b"%PDF-1.7\n")?)]),
        IndexMap::from([(tid1, topic1), (tid2, topic2)]),
    )?;
    let bytes1 = write(&original, Cursor::new(Vec::new()))?.into_inner();
    let pass1 = read(Cursor::new(&bytes1))?;
    let bytes2 = write(&pass1, Cursor::new(Vec::new()))?.into_inner();
    let pass2 = read(Cursor::new(&bytes2))?;
    diff_eq!(pass1, pass2);
    assert_eq!(AsRef::<Option<Project>>::as_ref(&pass1), AsRef::<Option<Project>>::as_ref(&original));
    assert_eq!(AsRef::<IndexMap<_, Document>>::as_ref(&pass1), AsRef::<IndexMap<_, Document>>::as_ref(&original));
    diff_eq!(AsRef::<IndexMap<_, Topic>>::as_ref(&pass1), AsRef::<IndexMap<_, Topic>>::as_ref(&original));
    let expected = EnumMap::from_fn(|kind| match kind {
        Extension::TopicType => &["Clash"][..],
        Extension::TopicStatus => &["Open"][..],
        Extension::Priority => &["High"][..],
        Extension::TopicLabel => &["Structural", "MEP"][..],
        Extension::User => &["architect@example.com", "lead@example.com", "engineer@example.com", "a@example.com", "b@example.com", "c@example.com"][..],
        Extension::SnippetType => &["IFC"][..],
        Extension::Stage => &["DD"][..],
    });
    for (kind, values) in AsRef::<EnumMap<Extension, IndexSet<Text>>>::as_ref(&pass1) {
        assert_eq!(values.iter().map(|value| value.as_str()).collect::<BTreeSet<_>>(), expected[kind].iter().copied().collect::<BTreeSet<_>>(), "extension {kind:?}");
    }
    Ok(())
}

#[test]
fn canonical_bcf3_xml_outputs_match_approved_snapshots() -> Result<(), Failure> {
    let tid = topic_uuid(0x0000_0000_0000_0000_0000_0000_0000_0001);
    let vid = viewpoint_uuid(0x0000_0000_0000_0000_0000_0000_0000_0002);
    let mut topic = sample_topic("Canonical issue")?;
    topic.viewpoints.insert(vid, sample_viewpoint(minimal_camera()?)?);
    let issues = sample_issues(tid, topic)?;
    let bytes = write(&issues, Cursor::new(Vec::new()))?.into_inner();
    let version = read_zip_text(&bytes, "bcf.version")?;
    let extensions = read_zip_text(&bytes, "extensions.xml")?;
    let markup = read_zip_text(&bytes, &format!("{tid}/markup.bcf"))?;
    let viewpoint = read_zip_text(&bytes, &format!("{tid}/{vid}.bcfv"))?;
    insta::with_settings!({ prepend_module_to_snapshot => false }, {
        insta::assert_snapshot!("bcf3-version", version);
        insta::assert_snapshot!("bcf3-extensions", extensions);
        insta::assert_snapshot!("bcf3-markup", markup);
        insta::assert_snapshot!("bcf3-viewpoint", viewpoint);
    });
    Ok(())
}

#[test]
fn namespaced_bcf3_xml_archive_decodes_all_parts() -> Result<(), Failure> {
    let tid = topic_uuid(0x0000_0000_0000_0000_0000_0000_0000_00AA);
    let vid = viewpoint_uuid(0x0000_0000_0000_0000_0000_0000_0000_00BB);
    let ns_version = r#"<?xml version="1.0" encoding="UTF-8"?><Version xmlns="http://www.buildingsmart-tech.org/bcf/version/3" VersionId="3.0"/>"#;
    let ns_project =
        r#"<?xml version="1.0" encoding="UTF-8"?><ProjectInfo xmlns="http://www.buildingsmart-tech.org/bcf/project/3"><Project ProjectId="NS-1"><Name>Namespaced</Name></Project></ProjectInfo>"#;
    let ns_extensions = r#"<?xml version="1.0" encoding="UTF-8"?><Extensions xmlns="http://www.buildingsmart-tech.org/bcf/extensions/3">
  <TopicTypes><TopicType>Clash</TopicType></TopicTypes>
  <TopicStatuses><TopicStatus>Open</TopicStatus></TopicStatuses>
</Extensions>"#;
    let ns_markup = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<Markup xmlns="http://www.buildingsmart-tech.org/bcf/markup/3">
  <Topic Guid="{tid}" TopicType="Clash" TopicStatus="Open">
    <Title>Namespaced Topic</Title>
    <CreationDate>2026-03-15T10:30:00Z</CreationDate>
    <CreationAuthor>user@example.com</CreationAuthor>
    <Viewpoints>
      <ViewPoint Guid="{vid}">
        <Viewpoint>{vid}.bcfv</Viewpoint>
      </ViewPoint>
    </Viewpoints>
  </Topic>
</Markup>"#
    );
    let ns_viewpoint = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<VisualizationInfo xmlns="http://www.buildingsmart-tech.org/bcf/visinfo/3" Guid="{vid}">
  <PerspectiveCamera>
    <CameraViewPoint><X>1</X><Y>2</Y><Z>3</Z></CameraViewPoint>
    <CameraDirection><X>0</X><Y>0</Y><Z>1</Z></CameraDirection>
    <CameraUpVector><X>0</X><Y>1</Y><Z>0</Z></CameraUpVector>
    <FieldOfView>60</FieldOfView>
    <AspectRatio>1.5</AspectRatio>
  </PerspectiveCamera>
</VisualizationInfo>"#
    );
    let bytes = zip_bytes(&[
        ("bcf.version", ns_version.as_bytes()),
        ("project.bcfp", ns_project.as_bytes()),
        ("extensions.xml", ns_extensions.as_bytes()),
        (&format!("{tid}/markup.bcf"), ns_markup.as_bytes()),
        (&format!("{tid}/{vid}.bcfv"), ns_viewpoint.as_bytes()),
    ])?;
    let issues = read(Cursor::new(bytes))?;
    assert_eq!(AsRef::<Option<Project>>::as_ref(&issues).as_ref().map(|project| project.id.as_str()), Some("NS-1"));
    let extensions = AsRef::<EnumMap<Extension, IndexSet<Text>>>::as_ref(&issues);
    assert_eq!(extensions[Extension::TopicType], IndexSet::from([text("Clash")?]));
    assert_eq!(extensions[Extension::TopicStatus], IndexSet::from([text("Open")?]));
    let topic = AsRef::<IndexMap<_, Topic>>::as_ref(&issues).get(&tid).ok_or(Failure::Missing(Missing::Topic))?;
    assert_eq!(topic.title.as_str(), "Namespaced Topic");
    let camera = topic.viewpoints.get(&vid).and_then(|viewpoint| viewpoint.visualization.as_ref()).ok_or(Failure::Missing(Missing::NamespacedCamera))?.camera;
    assert_eq!(camera.placement, minimal_camera()?.placement);
    assert_eq!(camera.projection, minimal_camera()?.projection);
    assert_eq!(camera.aspect_ratio, AspectRatio::try_new(1.5)?);
    Ok(())
}

#[rstest]
#[case::escape_parent_entry("../evil.xml", b"<x/>")]
#[case::leading_slash_entry("/etc/passwd", b"root")]
fn zip_archive_with_path_traversal_entry_is_refused_on_read(#[case] bad_entry: &str, #[case] payload: &[u8]) -> Result<(), Failure> {
    let bytes = zip_bytes(&[("bcf.version", VERSION_3.as_bytes()), (bad_entry, payload)])?;
    let got = read(Cursor::new(bytes));
    assert_matches!(got, Err(errors) if matches!(errors.first(), BcfError::Archive { .. }), "entry `{bad_entry}`");
    Ok(())
}

#[rstest]
#[case::parent_escape("../../etc/passwd")]
#[case::absolute_path("/etc/passwd")]
fn resource_reference_escaping_archive_root_is_refused_on_write(#[case] bad_ref: &str) -> Result<(), Failure> {
    let tid = topic_uuid(0x7001);
    let mut topic = sample_topic("Traversal write")?;
    topic.bim_snippet = Some(BimSnippet {
        snippet_type: text("IFC")?,
        reference: Resource { reference: text(bad_ref)?, content: Some(b"secret".to_vec().into_boxed_slice()) },
        reference_schema: text("https://example.com/schema")?,
    });
    let issues = sample_issues(tid, topic)?;
    let got = write(&issues, Cursor::new(Vec::new()));
    assert_matches!(got, Err(BcfError::Archive { .. }), "write traversal `{bad_ref}`");
    Ok(())
}

#[rstest]
#[case::exact_name("shared.bin", "shared.bin")]
#[case::case_insensitive("Shared.bin", "shared.bin")]
fn colliding_archive_entries_with_different_content_are_refused_on_write(#[case] first: &str, #[case] second: &str) -> Result<(), Failure> {
    let tid = topic_uuid(0x7002);
    let mut topic = sample_topic("Collision")?;
    topic.files = vec![
        File {
            ifc_project: None,
            ifc_spatial_structure_element: None,
            filename: Some(text(first)?),
            date: None,
            reference: Some(Resource { reference: text(first)?, content: Some(b"alpha".to_vec().into_boxed_slice()) }),
        },
        File {
            ifc_project: None,
            ifc_spatial_structure_element: None,
            filename: Some(text(second)?),
            date: None,
            reference: Some(Resource { reference: text(second)?, content: Some(b"beta".to_vec().into_boxed_slice()) }),
        },
    ];
    let issues = sample_issues(tid, topic)?;
    let got = write(&issues, Cursor::new(Vec::new()));
    assert_matches!(got, Err(BcfError::Archive { .. }), "different content at colliding entries `{first}` / `{second}` must be refused");
    Ok(())
}

#[test]
fn archive_read_refuses_ambiguous_case_insensitive_entry_names() -> Result<(), Failure> {
    let bytes = zip_bytes(&[("bcf.version", VERSION_3.as_bytes()), ("notes.txt", b"first note"), ("Notes.txt", b"second note")])?;
    assert_matches!(read(Cursor::new(bytes)), Err(errors) if matches!(errors.first(), BcfError::Archive { entry, .. } if entry.as_ref() == "notes.txt"));
    Ok(())
}

#[rstest]
#[case::unsupported_2_0("2.0")]
#[case::unsupported_4_0("4.0")]
fn unsupported_bcf_version_is_refused(#[case] version: &str) -> Result<(), Failure> {
    let xml = format!(r#"<?xml version="1.0" encoding="UTF-8"?><Version VersionId="{version}"/>"#);
    let bytes = zip_bytes(&[("bcf.version", xml.as_bytes())])?;
    let got = read(Cursor::new(bytes));
    assert_matches!(got, Err(errors) if matches!(errors.first(), BcfError::Version { found } if found.as_ref() == version), "version `{version}`");
    Ok(())
}

#[test]
fn corrupt_zip_and_missing_version_return_archive_error() -> Result<(), Failure> {
    assert_matches!(read(Cursor::new(b"not a zip archive")), Err(errors) if matches!(errors.first(), BcfError::Archive { entry, .. } if entry.as_ref() == "central directory"));
    let missing_version = zip_bytes(&[("extensions.xml", b"<Extensions/>")])?;
    assert_matches!(
        read(Cursor::new(missing_version)),
        Err(errors) if matches!(errors.first(), BcfError::Archive { entry, source: zip::result::ZipError::FileNotFound } if entry.as_ref() == "bcf.version")
    );
    Ok(())
}

#[test]
fn malformed_xml_returns_xml_error() -> Result<(), Failure> {
    let bytes = zip_bytes(&[("bcf.version", b"<Version VersionId=\"3.0\"><unclosed>")])?;
    assert_matches!(read(Cursor::new(bytes)), Err(errors) if matches!(errors.first(), BcfError::Xml { entry, .. } if entry.as_ref() == "bcf.version"));
    Ok(())
}

#[test]
fn duplicate_topic_guids_return_duplicate_error() -> Result<(), Failure> {
    let tid = topic_uuid(0x8001);
    let markup = format!(
        r#"<Markup><Topic Guid="{tid}" TopicType="Clash" TopicStatus="Open"><Title>Dup</Title><CreationDate>2026-03-15T10:30:00Z</CreationDate><CreationAuthor>a@b.c</CreationAuthor></Topic></Markup>"#
    );
    let bytes = zip_bytes(&[("bcf.version", VERSION_3.as_bytes()), ("folder_a/markup.bcf", markup.as_bytes()), ("folder_b/markup.bcf", markup.as_bytes())])?;
    assert_matches!(read(Cursor::new(bytes)), Err(errors) if matches!(errors.first(), BcfError::Duplicate { guid: Guid::Topic(duplicate), .. } if *duplicate == tid));
    Ok(())
}

#[test]
fn dangling_comment_viewpoint_and_document_reference_are_accumulated() -> Result<(), Failure> {
    let tid = topic_uuid(0x8002);
    let absent_vp = viewpoint_uuid(0x9001);
    let absent_doc = doc_uuid(0x9002);
    let mut topic = sample_topic("Dangling refs")?;
    topic.comments.insert(
        CommentUuid::from_untyped_uuid(Uuid::from_u128(0x9003)),
        Comment { date: timestamp("2026-03-15T10:30:00Z")?, author: text("a@b.c")?, remark: EitherOrBoth::Right(absent_vp), modified_date: None, modified_author: None },
    );
    topic.document_references.insert(DocumentReferenceUuid::from_untyped_uuid(Uuid::from_u128(0x9004)), DocumentReference { target: Either::Left(absent_doc), description: None });
    let got = Issues::new(None, EnumMap::default(), IndexMap::new(), IndexMap::from([(tid, topic)]));
    let Err(errors) = got else { return Err(Failure::Missing(Missing::DanglingReferenceErrors)) };
    assert_eq!(errors.len().get(), 2);
    assert_eq!(
        errors
            .iter()
            .filter_map(|error| match error {
                BcfError::Dangling { topic: subject, guid } if *subject == tid => Some(*guid),
                BcfError::Dangling { .. }
                | BcfError::Constrained(_)
                | BcfError::Number { .. }
                | BcfError::Integer { .. }
                | BcfError::Timestamp { .. }
                | BcfError::Uuid { .. }
                | BcfError::Uri { .. }
                | BcfError::Encoded { .. }
                | BcfError::Size { .. }
                | BcfError::Version { .. }
                | BcfError::Archive { .. }
                | BcfError::Xml { .. }
                | BcfError::Element { .. }
                | BcfError::Content { .. }
                | BcfError::Duplicate { .. } => None,
            })
            .collect::<IndexSet<_>>(),
        IndexSet::from([Guid::Viewpoint(absent_vp), Guid::Document(absent_doc)]),
    );
    Ok(())
}

#[rstest]
#[case::six_hex_rgb("1a2b3c", AlphaColor::<Srgb>::from_rgb8(0x1A, 0x2B, 0x3C))]
#[case::eight_hex_argb("80FF00AA", AlphaColor::<Srgb>::from_rgba8(0xFF, 0x00, 0xAA, 0x80))]
fn coloring_decodes_six_and_eight_hex_argb(#[case] hex: &str, #[case] want: AlphaColor<Srgb>) -> Result<(), Failure> {
    let tid = topic_uuid(0x8100);
    let vid = viewpoint_uuid(0x8101);
    let markup = format!(
        r#"<Markup><Topic Guid="{tid}" TopicType="Clash" TopicStatus="Open"><Title>Color</Title>
  <CreationDate>2026-03-15T10:30:00Z</CreationDate><CreationAuthor>a@b.c</CreationAuthor>
  <Viewpoints><ViewPoint Guid="{vid}"><Viewpoint>{vid}.bcfv</Viewpoint></ViewPoint></Viewpoints>
</Topic></Markup>"#
    );
    let bcfv = format!(
        r#"<VisualizationInfo Guid="{vid}">
  <Components><Coloring><Color Color="{hex}"><Components><Component IfcGuid="0000000000000000000001"/></Components></Color></Coloring></Components>
  <PerspectiveCamera>
    <CameraViewPoint><X>0</X><Y>0</Y><Z>0</Z></CameraViewPoint>
    <CameraDirection><X>0</X><Y>0</Y><Z>1</Z></CameraDirection>
    <CameraUpVector><X>0</X><Y>1</Y><Z>0</Z></CameraUpVector>
    <FieldOfView>60</FieldOfView><AspectRatio>1</AspectRatio>
  </PerspectiveCamera>
</VisualizationInfo>"#
    );
    let bytes = zip_bytes(&[("bcf.version", VERSION_3.as_bytes()), (&format!("{tid}/markup.bcf"), markup.as_bytes()), (&format!("{tid}/{vid}.bcfv"), bcfv.as_bytes())])?;
    let issues = read(Cursor::new(bytes))?;
    let vis = AsRef::<IndexMap<_, Topic>>::as_ref(&issues)[&tid].viewpoints[&vid].visualization.as_ref().ok_or(Failure::Missing(Missing::Visualization))?;
    assert_eq!(vis.components.coloring[0].color.to_rgba8(), want.to_rgba8(), "color `{hex}`");
    Ok(())
}

#[rstest]
#[case::wrong_length("FF", Either::Left(Constraint::Color(1)))]
#[case::non_hex("ZZZZZZ", Either::Right(Alphabet::Hexadecimal))]
fn coloring_refuses_malformed_hex(#[case] bad_hex: &str, #[case] expected: Either<Constraint, Alphabet>) -> Result<(), Failure> {
    let tid = topic_uuid(0x8102);
    let vid = viewpoint_uuid(0x8103);
    let markup = format!(
        r#"<Markup><Topic Guid="{tid}" TopicType="Clash" TopicStatus="Open"><Title>BadColor</Title>
  <CreationDate>2026-03-15T10:30:00Z</CreationDate><CreationAuthor>a@b.c</CreationAuthor>
  <Viewpoints><ViewPoint Guid="{vid}"><Viewpoint>{vid}.bcfv</Viewpoint></ViewPoint></Viewpoints>
</Topic></Markup>"#
    );
    let bcfv = format!(
        r#"<VisualizationInfo Guid="{vid}">
  <Components><Coloring><Color Color="{bad_hex}"><Components><Component IfcGuid="0000000000000000000001"/></Components></Color></Coloring></Components>
  <PerspectiveCamera>
    <CameraViewPoint><X>0</X><Y>0</Y><Z>0</Z></CameraViewPoint>
    <CameraDirection><X>0</X><Y>0</Y><Z>1</Z></CameraDirection>
    <CameraUpVector><X>0</X><Y>1</Y><Z>0</Z></CameraUpVector>
    <FieldOfView>60</FieldOfView><AspectRatio>1</AspectRatio>
  </PerspectiveCamera>
</VisualizationInfo>"#
    );
    let bytes = zip_bytes(&[("bcf.version", VERSION_3.as_bytes()), (&format!("{tid}/markup.bcf"), markup.as_bytes()), (&format!("{tid}/{vid}.bcfv"), bcfv.as_bytes())])?;
    let got = read(Cursor::new(bytes));
    let Err(errors) = got else { return Err(Failure::Missing(Missing::ColorRefusal)) };
    let BcfError::Content { source, .. } = errors.first() else { return Err(Failure::Missing(Missing::ColorContentError)) };
    let actual = match source.as_ref() {
        BcfError::Constrained(constraint) => Either::Left(constraint.clone()),
        BcfError::Encoded { alphabet, .. } => Either::Right(*alphabet),
        BcfError::Number { .. }
        | BcfError::Integer { .. }
        | BcfError::Timestamp { .. }
        | BcfError::Uuid { .. }
        | BcfError::Uri { .. }
        | BcfError::Size { .. }
        | BcfError::Version { .. }
        | BcfError::Archive { .. }
        | BcfError::Xml { .. }
        | BcfError::Element { .. }
        | BcfError::Content { .. }
        | BcfError::Duplicate { .. }
        | BcfError::Dangling { .. } => return Err(Failure::Missing(Missing::ColorConstraintOrEncodingError)),
    };
    assert_eq!(actual, expected, "color `{bad_hex}`");
    Ok(())
}

#[rstest]
#[case::with_offset("2026-06-01T14:30:00+02:00", Either::Left("2026-06-01T12:30:00Z"))]
#[case::civil_no_offset("2026-06-01T14:30:00", Either::Right(civil::date(2026, 6, 1).at(14, 30, 0, 0)))]
#[case::date_only("2026-06-01", Either::Right(civil::date(2026, 6, 1).at(0, 0, 0, 0)))]
fn datetime_preserves_offset_vs_civil_representation(#[case] raw: &str, #[case] expected: Either<&str, civil::DateTime>) -> Result<(), Failure> {
    let tid = topic_uuid(0x8200);
    let markup =
        format!(r#"<Markup><Topic Guid="{tid}" TopicType="Clash" TopicStatus="Open"><Title>Dates</Title><CreationDate>{raw}</CreationDate><CreationAuthor>a@b.c</CreationAuthor></Topic></Markup>"#);
    let bytes = zip_bytes(&[("bcf.version", VERSION_3.as_bytes()), (&format!("{tid}/markup.bcf"), markup.as_bytes())])?;
    let issues = read(Cursor::new(bytes))?;
    let date: DateTime = AsRef::<IndexMap<_, Topic>>::as_ref(&issues)[&tid].creation_date;
    assert_eq!(
        date,
        match expected {
            Either::Left(instant) => timestamp(instant)?,
            Either::Right(civil) => Either::Right(civil),
        },
        "raw `{raw}`"
    );
    Ok(())
}

#[property_test]
fn camera_frame_roundtrips_within_machine_tolerance(
    #[strategy = -1000.0_f64..1000.0] x: f64,
    #[strategy = -1000.0_f64..1000.0] y: f64,
    #[strategy = -1000.0_f64..1000.0] z: f64,
    #[strategy = -PI..PI] roll: f64,
    #[strategy = -1.4_f64..1.4] pitch: f64,
    #[strategy = -PI..PI] yaw: f64,
    #[strategy = 1.0_f64..170.0] fov: f64,
    #[strategy = 0.25_f64..4.0] aspect: f64,
    #[strategy = any::<bool>()] ortho: bool,
) {
    let placement = Isometry3::from_parts(Translation3::new(x, y, z), UnitQuaternion::from_euler_angles(roll, pitch, yaw));
    let projection = if ortho {
        Projection::Orthogonal(PositiveLength::try_new(Length::new::<meter>(fov)).map_err(|error| TestCaseError::fail(error.to_string()))?)
    } else {
        Projection::Perspective(rasm_bcf::FieldOfView::try_new(uom::si::f64::Angle::new::<uom::si::angle::degree>(fov)).map_err(|error| TestCaseError::fail(error.to_string()))?)
    };
    let camera = Camera { placement, projection, aspect_ratio: AspectRatio::try_new(aspect).map_err(|error| TestCaseError::fail(error.to_string()))? };
    let tid = topic_uuid(0xAA01);
    let vid = viewpoint_uuid(0xAA02);
    let mut topic = sample_topic("Prop").map_err(|error| TestCaseError::fail(error.to_string()))?;
    topic.viewpoints.insert(
        vid,
        Viewpoint { visualization: Some(Visualization { components: Components::default(), camera, lines: Vec::new(), clipping_planes: Vec::new(), bitmaps: Vec::new() }), snapshot: None },
    );
    let issues = sample_issues(tid, topic).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let bytes1 = write(&issues, Cursor::new(Vec::new())).map_err(|error| TestCaseError::fail(error.to_string()))?.into_inner();
    let pass1 = read(Cursor::new(&bytes1)).map_err(|errors| TestCaseError::fail(format!("{errors:?}")))?;
    let bytes2 = write(&pass1, Cursor::new(Vec::new())).map_err(|error| TestCaseError::fail(error.to_string()))?.into_inner();
    let pass2 = read(Cursor::new(&bytes2)).map_err(|errors| TestCaseError::fail(format!("{errors:?}")))?;
    let cam1 = AsRef::<IndexMap<_, Topic>>::as_ref(&pass1)[&tid].viewpoints[&vid].visualization.as_ref().ok_or_else(|| TestCaseError::fail("missing vis"))?.camera;
    let cam2 = AsRef::<IndexMap<_, Topic>>::as_ref(&pass2)[&tid].viewpoints[&vid].visualization.as_ref().ok_or_else(|| TestCaseError::fail("missing vis"))?.camera;
    prop_assert_eq!(cam1.aspect_ratio, camera.aspect_ratio);
    let projection_error = match (camera.projection, cam1.projection) {
        (Projection::Orthogonal(expected), Projection::Orthogonal(actual)) => (expected.get::<meter>() - actual.get::<meter>()).abs(),
        (Projection::Perspective(expected), Projection::Perspective(actual)) => (expected.into_inner().get::<uom::si::angle::degree>() - actual.into_inner().get::<uom::si::angle::degree>()).abs(),
        (Projection::Orthogonal(_), Projection::Perspective(_)) | (Projection::Perspective(_), Projection::Orthogonal(_)) => f64::INFINITY,
    };
    prop_assert!(projection_error <= 1.0e-12, "projection {:?} did not preserve {:?}", cam1.projection, camera.projection);
    prop_assert!((cam1.placement.translation.vector - placement.translation.vector).norm() <= 1.0e-12);
    prop_assert!((cam1.placement.rotation.transform_vector(&Vector3::z()) - placement.rotation.transform_vector(&Vector3::z())).norm() <= 1.0e-12);
    prop_assert!((cam1.placement.rotation.transform_vector(&Vector3::y()) - placement.rotation.transform_vector(&Vector3::y())).norm() <= 1.0e-12);
    prop_assert!((cam2.placement.translation.vector - cam1.placement.translation.vector).norm() <= 1.0e-12);
    prop_assert!((cam2.placement.rotation.transform_vector(&Vector3::z()) - cam1.placement.rotation.transform_vector(&Vector3::z())).norm() <= 1.0e-12);
    prop_assert!((cam2.placement.rotation.transform_vector(&Vector3::y()) - cam1.placement.rotation.transform_vector(&Vector3::y())).norm() <= 1.0e-12);
    prop_assert_eq!(cam2.aspect_ratio, cam1.aspect_ratio);
    prop_assert_eq!(cam2.projection, cam1.projection);
}
