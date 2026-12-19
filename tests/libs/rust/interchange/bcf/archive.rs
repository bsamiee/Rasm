use core::assert_matches;
use core::f64::consts::PI;
use core::panic::Location;
use std::collections::BTreeSet;
use std::io::{self, Cursor};

use color::{AlphaColor, Rgba8, Srgb};
use enum_map::{EnumMap, enum_map};
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, EitherOrBoth};
use jiff::civil;
use nalgebra::{Isometry3, Point3, Translation3, Unit, UnitQuaternion, Vector3};
use newtype_uuid::TypedUuid;
use nonempty_collections::nev;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_bcf::markup::{BimSnippet, Comment, DocumentReference, File, Resource, Topic, Viewpoint};
use rasm_bcf::visualization::{Bitmap, Camera, ClippingPlane, Coloring, Component, Components, FieldOfView, Image, Line, Projection, ViewSetupHint, Visibility, Visualization};
use rasm_bcf::{Alphabet, BcfError, Collision, Constraint, Document, Extension, Guid, IfcGuid, Issues, Project, Text};
use rasm_drawing::PositiveLength;
use rasm_testing::PNG_1X1;
use rstest::rstest;
use typed_floats::tf64::StrictlyPositiveFinite;
use typed_path::CheckedPathError;
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::meter;
use uuid::Uuid;
use zip::ZipArchive;

use crate::errors::Failure;
use crate::fixtures::{JPEG_1X1, VERSION_3, doc_with, markup_entry, minimal_camera, roundtrip, sample_issues, sample_topic, sample_viewpoint, timestamp, viewpoint_fixture, zip_fixture};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn bcf3_write_then_read_is_idempotent_on_second_pass() -> Result<(), Failure> {
    let tid1 = TypedUuid::<Topic>::from_u128(0x1001);
    let tid2 = TypedUuid::<Topic>::from_u128(0x1002);
    let vid1 = TypedUuid::<Viewpoint>::from_u128(0x2001);
    let vid2 = TypedUuid::<Viewpoint>::from_u128(0x2002);
    let cid1 = TypedUuid::<Comment>::from_u128(0x3001);
    let cid2 = TypedUuid::<Comment>::from_u128(0x3002);
    let cid3 = TypedUuid::<Comment>::from_u128(0x3003);
    let did = TypedUuid::<Document>::from_u128(0x4001);
    let drid1 = TypedUuid::<DocumentReference>::from_u128(0x5001);
    let drid2 = TypedUuid::<DocumentReference>::from_u128(0x5002);
    let wall = IfcGuid::from(Uuid::from_u128(0x9808_FCDB_DC18_478E_A217_628E_E83D_5551));
    let slab = IfcGuid::from(Uuid::from_u128(0x0102_0304_0506_0708_090A_0B0C_0D0E_0F10));
    let vis = Visualization {
        components: Components {
            selection: vec![Component { originating_system: Some(Text::try_new("Revit")?), reference: EitherOrBoth::Both(wall, Text::try_new("wall-42")?) }],
            visibility: Some(Visibility {
                default: true,
                view_setup_hints: [ViewSetupHint::Spaces, ViewSetupHint::Openings].into_iter().collect(),
                exceptions: vec![Component { originating_system: None, reference: EitherOrBoth::Left(slab) }],
            }),
            coloring: vec![
                Coloring { color: AlphaColor::<Srgb>::from_rgb8(0x12, 0x34, 0x56), components: nev![Component { originating_system: None, reference: EitherOrBoth::Left(wall) }] },
                Coloring {
                    color: AlphaColor::<Srgb>::from_rgba8(0xAA, 0xBB, 0xCC, 0x80),
                    components: nev![Component { originating_system: None, reference: EitherOrBoth::Right(Text::try_new("tool-9")?) }],
                },
            ],
        },
        camera: minimal_camera()?,
        lines: vec![Line { start: Point3::new(0.0, 0.0, 0.0), end: Point3::new(1.0, 2.0, 3.0) }],
        clipping_planes: vec![ClippingPlane { location: Point3::new(0.0, 0.0, 5.0), direction: Unit::new_normalize(Vector3::new(0.0, 0.0, -1.0)) }],
        bitmaps: vec![Bitmap { image: Image::try_from(Box::<[u8]>::from(JPEG_1X1))?, placement: Isometry3::translation(2.0, 3.0, 4.0), height: PositiveLength::try_new(Length::new::<meter>(2.5))? }],
    };
    let orthogonal = Camera {
        placement: Isometry3::translation(4.0, -5.0, 6.0),
        projection: Projection::Orthogonal(PositiveLength::try_new(Length::new::<meter>(12.5))?),
        aspect_ratio: StrictlyPositiveFinite::new(4.0 / 3.0)?,
    };
    let topic1 = Topic {
        files: vec![
            File {
                ifc_project: Some(wall),
                ifc_spatial_structure_element: Some(slab),
                filename: Some(Text::try_new("model.ifc")?),
                date: Some(timestamp("2026-01-01T00:00:00Z")?),
                reference: Some(Resource { reference: Text::try_new("https://example.com/model.ifc")?, content: None }),
            },
            File {
                ifc_project: None,
                ifc_spatial_structure_element: None,
                filename: Some(Text::try_new("local.ifc")?),
                date: Some(Either::Right(civil::date(2026, 2, 10).at(8, 15, 0, 0))),
                reference: Some(Resource { reference: Text::try_new("local.ifc")?, content: Some(b"ISO-10303-21;".to_vec().into_boxed_slice()) }),
            },
        ],
        server_assigned_id: Some(Text::try_new("ISSUE-42")?),
        reference_links: vec![Text::try_new("https://tracker.example.com/42")?],
        priority: Some(Text::try_new("High")?),
        index: Some(7),
        labels: IndexSet::from([Text::try_new("Structural")?, Text::try_new("MEP")?]),
        modified_date: Some(timestamp("2026-03-16T11:00:00Z")?),
        modified_author: Some(Text::try_new("lead@example.com")?),
        due_date: Some(Either::Right(civil::date(2026, 4, 1).at(0, 0, 0, 0))),
        assigned_to: Some(Text::try_new("engineer@example.com")?),
        stage: Some(Text::try_new("DD")?),
        description: Some(Text::try_new("Duct intersects primary beam.")?),
        bim_snippet: Some(BimSnippet {
            snippet_type: Text::try_new("IFC")?,
            reference: Resource { reference: Text::try_new("snippet.ifc")?, content: Some(b"SNIPPET".to_vec().into_boxed_slice()) },
            reference_schema: Text::try_new("https://standards.buildingsmart.org/IFC/RELEASE/IFC4X3")?,
        }),
        document_references: IndexMap::from([
            (drid1, DocumentReference { target: Either::Left(did), description: Some(Text::try_new("Attached spec")?) }),
            (drid2, DocumentReference { target: Either::Right(Text::try_new("https://example.com/spec.pdf")?), description: None }),
        ]),
        related_topics: IndexSet::from([tid2]),
        comments: IndexMap::from([
            (cid1, Comment {
                date: timestamp("2026-03-15T12:00:00Z")?,
                author: Text::try_new("a@example.com")?,
                remark: EitherOrBoth::Both(Text::try_new("See camera")?, vid1),
                modified_date: Some(timestamp("2026-03-15T12:30:00Z")?),
                modified_author: Some(Text::try_new("b@example.com")?),
            }),
            (cid2, Comment {
                date: timestamp("2026-03-15T13:00:00Z")?,
                author: Text::try_new("b@example.com")?,
                remark: EitherOrBoth::Left(Text::try_new("Text only")?),
                modified_date: None,
                modified_author: None,
            }),
            (cid3, Comment { date: timestamp("2026-03-15T14:00:00Z")?, author: Text::try_new("c@example.com")?, remark: EitherOrBoth::Right(vid2), modified_date: None, modified_author: None }),
        ]),
        viewpoints: IndexMap::from([(vid1, Viewpoint { visualization: Some(vis), snapshot: Some(Image::try_from(Box::<[u8]>::from(PNG_1X1))?) }), (vid2, sample_viewpoint(orthogonal)?)]),
        ..sample_topic("Beam clash")?
    };
    let topic2 = sample_topic("Related check")?;
    let original = Issues::new(
        Some(Project { id: Text::try_new("PRJ-100")?, name: Some(Text::try_new("Bridge")?) }),
        enum_map! {
            Extension::TopicType => IndexSet::from([Text::try_new("Clash")?]),
            Extension::TopicStatus => IndexSet::from([Text::try_new("Open")?]),
            _ => IndexSet::new(),
        },
        IndexMap::from([(did, doc_with("spec.pdf", b"%PDF-1.7\n")?)]),
        IndexMap::from([(tid1, topic1), (tid2, topic2)]),
    )?;
    let pass1 = roundtrip(&original)?;
    let pass2 = roundtrip(&pass1)?;
    similar_asserts::assert_eq!(pass1, pass2);
    assert_eq!(&pass1.project, &original.project);
    assert_eq!(&pass1.documents, &original.documents);
    similar_asserts::assert_eq!(&pass1.topics, &original.topics);
    let expected = EnumMap::from_fn(|kind| match kind {
        Extension::TopicType => &["Clash"][..],
        Extension::TopicStatus => &["Open"][..],
        Extension::Priority => &["High"][..],
        Extension::TopicLabel => &["Structural", "MEP"][..],
        Extension::User => &["architect@example.com", "lead@example.com", "engineer@example.com", "a@example.com", "b@example.com", "c@example.com"][..],
        Extension::SnippetType => &["IFC"][..],
        Extension::Stage => &["DD"][..],
    });
    assert_eq!(EnumMap::from_fn(|kind| pass1.extensions[kind].iter().map(|value| value.as_str()).collect::<BTreeSet<_>>()), expected.map(|_, names| names.iter().copied().collect::<BTreeSet<_>>()));
    Ok(())
}

#[test]
fn canonical_bcf3_xml_outputs_match_approved_snapshots() -> Result<(), Failure> {
    let tid = TypedUuid::<Topic>::from_u128(1);
    let vid = TypedUuid::<Viewpoint>::from_u128(2);
    let topic = Topic { viewpoints: IndexMap::from([(vid, sample_viewpoint(minimal_camera()?)?)]), ..sample_topic("Canonical issue")? };
    let mut archive = ZipArchive::new(sample_issues(tid, topic)?.write(Cursor::new(Vec::new()))?)?;
    let version = io::read_to_string(archive.by_name("bcf.version")?)?;
    let extensions = io::read_to_string(archive.by_name("extensions.xml")?)?;
    let markup = io::read_to_string(archive.by_name(&markup_entry(tid))?)?;
    let viewpoint = io::read_to_string(archive.by_name(&format!("{tid}/{vid}.bcfv"))?)?;
    insta::assert_snapshot!("bcf3-version", version);
    insta::assert_snapshot!("bcf3-extensions", extensions);
    insta::assert_snapshot!("bcf3-markup", markup);
    insta::assert_snapshot!("bcf3-viewpoint", viewpoint);
    Ok(())
}

#[test]
fn namespaced_bcf3_xml_archive_decodes_all_parts() -> Result<(), Failure> {
    let tid = TypedUuid::<Topic>::from_u128(0xAA);
    let vid = TypedUuid::<Viewpoint>::from_u128(0xBB);
    let viewpoint_file = format!("{vid}.bcfv");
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
        <Viewpoint>{viewpoint_file}</Viewpoint>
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
    let issues = Issues::read(zip_fixture(&[
        ("bcf.version", ns_version.as_bytes()),
        ("project.bcfp", ns_project.as_bytes()),
        ("extensions.xml", ns_extensions.as_bytes()),
        (&markup_entry(tid), ns_markup.as_bytes()),
        (&format!("{tid}/{viewpoint_file}"), ns_viewpoint.as_bytes()),
    ])?)?;
    assert_eq!(issues.project.as_ref().map(|project| project.id.as_str()), Some("NS-1"));
    let extensions = &issues.extensions;
    assert_eq!(extensions[Extension::TopicType], IndexSet::from([Text::try_new("Clash")?]));
    assert_eq!(extensions[Extension::TopicStatus], IndexSet::from([Text::try_new("Open")?]));
    let topic = issues.topics.get(&tid).ok_or(Location::caller())?;
    assert_eq!(topic.title.as_str(), "Namespaced Topic");
    let camera = topic.viewpoints.get(&vid).and_then(|viewpoint| viewpoint.visualization.as_ref()).ok_or(Location::caller())?.camera;
    assert_eq!(camera, Camera { aspect_ratio: StrictlyPositiveFinite::new(1.5)?, ..minimal_camera()? });
    Ok(())
}

#[rstest]
#[case::escape_parent_entry("../evil.xml", b"<x/>", CheckedPathError::PathTraversalAttack)]
#[case::leading_slash_entry("/etc/passwd", b"root", CheckedPathError::UnexpectedRoot)]
fn zip_archive_with_path_traversal_entry_is_refused_on_read(#[case] bad_entry: &str, #[case] payload: &[u8], #[case] reason: CheckedPathError) -> Result<(), Failure> {
    let bytes = zip_fixture(&[("bcf.version", VERSION_3.as_bytes()), (bad_entry, payload)])?;
    let got = Issues::read(bytes);
    assert_matches!(got, Err(errors) if matches!(errors.first(), BcfError::Path { entry, source } if entry.as_ref() == bad_entry && source == &reason), "entry `{bad_entry}`");
    Ok(())
}

#[rstest]
#[case::parent_escape("../../etc/passwd", CheckedPathError::PathTraversalAttack)]
#[case::absolute_path("/etc/passwd", CheckedPathError::UnexpectedRoot)]
fn resource_reference_escaping_archive_root_is_refused_on_write(#[case] bad_ref: &str, #[case] reason: CheckedPathError) -> Result<(), Failure> {
    let tid = TypedUuid::<Topic>::from_u128(0x7001);
    let mut topic = sample_topic("Traversal write")?;
    topic.bim_snippet = Some(BimSnippet {
        snippet_type: Text::try_new("IFC")?,
        reference: Resource { reference: Text::try_new(bad_ref)?, content: Some(b"secret".to_vec().into_boxed_slice()) },
        reference_schema: Text::try_new("https://example.com/schema")?,
    });
    let issues = sample_issues(tid, topic)?;
    let got = issues.write(Cursor::new(Vec::new()));
    assert_matches!(got, Err(BcfError::Path { source, .. }) if source == reason, "write traversal `{bad_ref}`");
    Ok(())
}

#[rstest]
#[case::exact_name("shared.bin", "shared.bin")]
#[case::case_insensitive("Shared.bin", "shared.bin")]
fn colliding_archive_entries_with_different_content_are_refused_on_write(#[case] first: &str, #[case] second: &str) -> Result<(), Failure> {
    let tid = TypedUuid::<Topic>::from_u128(0x7002);
    let files = [(first, b"alpha".as_slice()), (second, b"beta".as_slice())]
        .into_iter()
        .map(|(name, content)| {
            let name = Text::try_new(name)?;
            Ok(File { ifc_project: None, ifc_spatial_structure_element: None, filename: Some(name.clone()), date: None, reference: Some(Resource { reference: name, content: Some(content.into()) }) })
        })
        .collect::<Result<_, BcfError>>()?;
    let topic = Topic { files, ..sample_topic("Collision")? };
    let issues = sample_issues(tid, topic)?;
    let got = issues.write(Cursor::new(Vec::new()));
    assert_matches!(got, Err(BcfError::Duplicate { collision: Collision::Content, .. }), "different content at colliding entries `{first}` / `{second}` must be refused");
    Ok(())
}

#[test]
fn archive_read_refuses_ambiguous_case_insensitive_entry_names() -> Result<(), Failure> {
    let bytes = zip_fixture(&[("bcf.version", VERSION_3.as_bytes()), ("notes.txt", b"first note"), ("Notes.txt", b"second note")])?;
    assert_matches!(
        Issues::read(bytes),
        Err(errors) if matches!(errors.split_first(), (BcfError::Duplicate { entry, collision: Collision::Name }, []) if entry.as_ref() == "notes.txt")
    );
    Ok(())
}

#[rstest]
#[case::unsupported_2_0("2.0")]
#[case::unsupported_4_0("4.0")]
fn unsupported_bcf_version_is_refused(#[case] version: &str) -> Result<(), Failure> {
    let xml = format!(r#"<?xml version="1.0" encoding="UTF-8"?><Version VersionId="{version}"/>"#);
    let bytes = zip_fixture(&[("bcf.version", xml.as_bytes())])?;
    let got = Issues::read(bytes);
    assert_matches!(got, Err(errors) if matches!(errors.first(), BcfError::Version { found } if found.as_ref() == version), "version `{version}`");
    Ok(())
}

#[test]
fn corrupt_zip_and_missing_version_return_archive_error() -> Result<(), Failure> {
    assert_matches!(Issues::read(Cursor::new(b"not a zip archive")), Err(errors) if matches!(errors.first(), BcfError::Archive { entry, .. } if entry.as_ref() == "central directory"));
    let missing_version = zip_fixture(&[("extensions.xml", b"<Extensions/>")])?;
    assert_matches!(
        Issues::read(missing_version),
        Err(errors) if matches!(errors.first(), BcfError::Archive { entry, source: zip::result::ZipError::FileNotFound } if entry.as_ref() == "bcf.version")
    );
    Ok(())
}

#[test]
fn malformed_xml_returns_xml_error() -> Result<(), Failure> {
    let bytes = zip_fixture(&[("bcf.version", b"<Version VersionId=\"3.0\"><unclosed>")])?;
    assert_matches!(Issues::read(bytes), Err(errors) if matches!(errors.first(), BcfError::Xml { entry, .. } if entry.as_ref() == "bcf.version"));
    Ok(())
}

#[test]
fn duplicate_topic_guids_return_duplicate_error() -> Result<(), Failure> {
    let tid = TypedUuid::<Topic>::from_u128(0x8001);
    let markup = format!(
        r#"<Markup><Topic Guid="{tid}" TopicType="Clash" TopicStatus="Open"><Title>Dup</Title><CreationDate>2026-03-15T10:30:00Z</CreationDate><CreationAuthor>a@b.c</CreationAuthor></Topic></Markup>"#
    );
    let bytes = zip_fixture(&[("bcf.version", VERSION_3.as_bytes()), ("folder_a/markup.bcf", markup.as_bytes()), ("folder_b/markup.bcf", markup.as_bytes())])?;
    assert_matches!(Issues::read(bytes), Err(errors) if matches!(errors.first(), BcfError::Duplicate { collision: Collision::Guid(Guid::Topic(duplicate)), .. } if *duplicate == tid));
    Ok(())
}

#[test]
fn dangling_comment_viewpoint_and_document_reference_are_accumulated() -> Result<(), Failure> {
    let tid = TypedUuid::<Topic>::from_u128(0x8002);
    let absent_vp = TypedUuid::<Viewpoint>::from_u128(0x9001);
    let absent_doc = TypedUuid::<Document>::from_u128(0x9002);
    let mut topic = sample_topic("Dangling refs")?;
    topic.comments.insert(TypedUuid::<Comment>::from_u128(0x9003), Comment {
        date: timestamp("2026-03-15T10:30:00Z")?,
        author: Text::try_new("a@b.c")?,
        remark: EitherOrBoth::Right(absent_vp),
        modified_date: None,
        modified_author: None,
    });
    topic.document_references.insert(TypedUuid::<DocumentReference>::from_u128(0x9004), DocumentReference { target: Either::Left(absent_doc), description: None });
    let errors = Issues::new(None, EnumMap::default(), IndexMap::new(), IndexMap::from([(tid, topic)])).err().ok_or(Location::caller())?;
    assert_matches!(
        &errors[..],
        [BcfError::Dangling { topic: first, guid: Guid::Viewpoint(viewpoint) }, BcfError::Dangling { topic: second, guid: Guid::Document(document) }]
        | [BcfError::Dangling { topic: second, guid: Guid::Document(document) }, BcfError::Dangling { topic: first, guid: Guid::Viewpoint(viewpoint) }]
        if (*first, *second, *viewpoint, *document) == (tid, tid, absent_vp, absent_doc)
    );
    Ok(())
}

#[rstest]
#[case::six_hex_rgb("1a2b3c", Ok(Rgba8 { r: 0x1A, g: 0x2B, b: 0x3C, a: 0xFF }))]
#[case::eight_hex_argb("80FF00AA", Ok(Rgba8 { r: 0xFF, g: 0x00, b: 0xAA, a: 0x80 }))]
#[case::wrong_length("FF", Err(Either::Left(Constraint::Color(1))))]
#[case::non_hex("ZZZZZZ", Err(Either::Right(())))]
fn coloring_decodes_rgb_and_argb_or_reports_the_malformed_color(#[case] hex: &str, #[case] expected: Result<Rgba8, Either<Constraint, ()>>) -> Result<(), Failure> {
    let tid = TypedUuid::<Topic>::from_u128(0x8100);
    let vid = TypedUuid::<Viewpoint>::from_u128(0x8101);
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
    let actual = match Issues::read(viewpoint_fixture(tid, vid, "Color", &bcfv)?) {
        Ok(issues) => {
            let visualization = issues.topics[&tid].viewpoints[&vid].visualization.as_ref().ok_or(Location::caller())?;
            Ok(Ok(visualization.components.coloring.iter().map(|coloring| coloring.color.to_rgba8()).collect::<Vec<_>>()))
        }
        Err(errors) => match &errors[..] {
            [BcfError::Content { source: deref!(BcfError::Constrained(constraint)), .. }] => Ok(Err(Either::Left(constraint.clone()))),
            [BcfError::Content { source: deref!(BcfError::Encoded { alphabet: Alphabet::Hex, text, .. }), .. }] if text.as_ref() == hex => Ok(Err(Either::Right(()))),
            _ => Err(Failure::from(errors)),
        },
    }?;
    assert_eq!(actual, expected.map(|color| vec![color]), "color `{hex}`");
    Ok(())
}

#[rstest]
#[case::with_offset("2026-06-01T14:30:00+02:00", Either::Left("2026-06-01T12:30:00Z"))]
#[case::civil_no_offset("2026-06-01T14:30:00", Either::Right(civil::date(2026, 6, 1).at(14, 30, 0, 0)))]
#[case::date_only("2026-06-01", Either::Right(civil::date(2026, 6, 1).at(0, 0, 0, 0)))]
fn datetime_preserves_offset_vs_civil_representation(#[case] raw: &str, #[case] expected: Either<&str, civil::DateTime>) -> Result<(), Failure> {
    let tid = TypedUuid::<Topic>::from_u128(0x8200);
    let markup =
        format!(r#"<Markup><Topic Guid="{tid}" TopicType="Clash" TopicStatus="Open"><Title>Dates</Title><CreationDate>{raw}</CreationDate><CreationAuthor>a@b.c</CreationAuthor></Topic></Markup>"#);
    let bytes = zip_fixture(&[("bcf.version", VERSION_3.as_bytes()), (&markup_entry(tid), markup.as_bytes())])?;
    let issues = Issues::read(bytes)?;
    let date = issues.topics[&tid].creation_date;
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
    ortho: bool,
) {
    let placement = Isometry3::from_parts(Translation3::new(x, y, z), UnitQuaternion::from_euler_angles(roll, pitch, yaw));
    let projection = if ortho { Projection::Orthogonal(PositiveLength::try_new(Length::new::<meter>(fov))?) } else { Projection::Perspective(FieldOfView::try_new(Angle::new::<degree>(fov))?) };
    let camera = Camera { placement, projection, aspect_ratio: StrictlyPositiveFinite::new(aspect)? };
    let tid = TypedUuid::<Topic>::from_u128(0xAA01);
    let vid = TypedUuid::<Viewpoint>::from_u128(0xAA02);
    let mut topic = sample_topic("Prop")?;
    topic.viewpoints.insert(vid, Viewpoint {
        visualization: Some(Visualization { components: Components::default(), camera, lines: Vec::new(), clipping_planes: Vec::new(), bitmaps: Vec::new() }),
        snapshot: None,
    });
    let issues = sample_issues(tid, topic)?;
    let read_camera =
        |archive: &Issues| archive.topics.get(&tid).and_then(|found| found.viewpoints.get(&vid)).and_then(|viewpoint| viewpoint.visualization.as_ref()).map(|visualization| visualization.camera);
    let pass1 = roundtrip(&issues)?;
    let pass2 = roundtrip(&pass1)?;
    let cam1 = read_camera(&pass1).ok_or(Failure::from(Location::caller()))?;
    let cam2 = read_camera(&pass2).ok_or(Failure::from(Location::caller()))?;
    prop_assert_eq!(cam1.aspect_ratio, camera.aspect_ratio);
    let projection_error = match (camera.projection, cam1.projection) {
        (Projection::Orthogonal(expected), Projection::Orthogonal(actual)) => (expected.get::<meter>() - actual.get::<meter>()).abs(),
        (Projection::Perspective(expected), Projection::Perspective(actual)) => (expected.into_inner().get::<degree>() - actual.into_inner().get::<degree>()).abs(),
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
