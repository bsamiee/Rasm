use std::io::{Cursor, Write};

use enum_map::EnumMap;
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, Itertools as _};
use jiff::{Timestamp, civil};
use nalgebra::Isometry3;
use newtype_uuid::TypedUuid;
use rasm_bcf::issues::{Document, Project};
use rasm_bcf::markup::{Topic, Viewpoint};
use rasm_bcf::visualization::{Camera, Components, FieldOfView, Image, Projection, Visualization};
use rasm_bcf::{Issues, Text};
use rasm_testing::fixtures::PNG_1X1;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::degree;
use uom::si::f64::Angle;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn roundtrip(issues: &Issues) -> Result<Issues, Failure> { Ok(Issues::read(issues.write(Cursor::new(Vec::new()))?)?) }

pub(super) fn markup_entry(topic: TypedUuid<Topic>) -> String { format!("{topic}/markup.bcf") }

pub(super) fn timestamp(value: &str) -> Result<Either<Timestamp, civil::DateTime>, Failure> { Ok(Either::Left(value.parse()?)) }

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [ARCHIVES]

pub(super) fn zip_fixture(version: Option<&str>, entries: &[(&str, &[u8])]) -> Result<Cursor<Vec<u8>>, Failure> {
    let mut writer = ZipWriter::new(Cursor::new(Vec::new()));
    let options = SimpleFileOptions::DEFAULT.compression_method(CompressionMethod::Stored);
    let version = version.map(|id| format!(r#"<?xml version="1.0" encoding="UTF-8"?><Version VersionId="{id}"/>"#));
    version.iter().map(|xml| ("bcf.version", xml.as_bytes())).chain(entries.iter().copied()).try_for_each(|(name, bytes)| -> Result<(), Failure> {
        writer.start_file(name, options)?;
        Ok(Write::write_all(&mut writer, bytes)?)
    })?;
    Ok(writer.finish()?)
}

pub(super) fn viewpoint_fixture(topic: TypedUuid<Topic>, viewpoint: TypedUuid<Viewpoint>, title: &str, visualization: &str) -> Result<Cursor<Vec<u8>>, Failure> {
    let file = format!("{viewpoint}.bcfv");
    let markup = markup_fixture(topic, title, "2026-03-15T10:30:00Z", &format!(r#"<Viewpoints><ViewPoint Guid="{viewpoint}"><Viewpoint>{file}</Viewpoint></ViewPoint></Viewpoints>"#));
    zip_fixture(Some("3.0"), &[(&markup_entry(topic), markup.as_bytes()), (&format!("{topic}/{file}"), visualization.as_bytes())])
}

pub(super) fn markup_fixture(topic: TypedUuid<Topic>, title: &str, created: &str, viewpoints: &str) -> String {
    format!(
        r#"<Markup><Topic Guid="{topic}" TopicType="Clash" TopicStatus="Open"><Title>{title}</Title>
  <CreationDate>{created}</CreationDate><CreationAuthor>a@b.c</CreationAuthor>{viewpoints}
</Topic></Markup>"#
    )
}

pub(super) fn perspective_camera_xml(eye: [&str; 3], direction: [&str; 3], up: [&str; 3], aspect_ratio: Option<f64>) -> String {
    let vector = |[x, y, z]: [&str; 3]| format!("<X>{x}</X><Y>{y}</Y><Z>{z}</Z>");
    let [eye, direction, up] = [eye, direction, up].map(vector);
    let aspect = aspect_ratio.iter().format_with("", |ratio, emit| emit(&format_args!("<AspectRatio>{ratio}</AspectRatio>")));
    format!(
        "<PerspectiveCamera><CameraViewPoint>{eye}</CameraViewPoint><CameraDirection>{direction}</CameraDirection>\
         <CameraUpVector>{up}</CameraUpVector><FieldOfView>60</FieldOfView>{aspect}</PerspectiveCamera>"
    )
}

// --- [ISSUES]

pub(super) fn sample_issues(topic_id: TypedUuid<Topic>, topic: Topic) -> Result<Issues, Failure> {
    Ok(Issues::new(Some(Project { id: Text::try_new("PRJ-01")?, name: Some(Text::try_new("Tower")?) }), EnumMap::default(), IndexMap::new(), IndexMap::from([(topic_id, topic)]))?)
}

pub(super) fn sample_topic(title: &str) -> Result<Topic, Failure> {
    Ok(Topic {
        files: Vec::new(),
        server_assigned_id: None,
        r#type: Some(Text::try_new("Clash")?),
        status: Some(Text::try_new("Open")?),
        reference_links: Vec::new(),
        title: Text::try_new(title)?,
        priority: None,
        index: None,
        labels: IndexSet::new(),
        creation_date: timestamp("2026-03-15T10:30:00Z")?,
        creation_author: Text::try_new("architect@example.com")?,
        modified_date: None,
        modified_author: None,
        due_date: None,
        assigned_to: None,
        stage: None,
        description: None,
        bim_snippet: None,
        document_references: IndexMap::new(),
        related_topics: IndexSet::new(),
        comments: IndexMap::new(),
        viewpoints: IndexMap::new(),
    })
}

pub(super) fn doc_with(name: &str, content: &[u8]) -> Result<Document, Failure> { Ok(Document { filename: Text::try_new(name)?, description: None, content: content.into() }) }

// --- [VISUALIZATIONS]

pub(super) fn sample_viewpoint(camera: Camera) -> Result<Viewpoint, Failure> {
    Ok(Viewpoint { visualization: Some(sample_visualization(camera)), snapshot: Some(Image::try_from(Box::<[u8]>::from(PNG_1X1))?) })
}

pub(super) fn sample_visualization(camera: Camera) -> Visualization { Visualization { components: Components::default(), camera, lines: Vec::new(), clipping_planes: Vec::new(), bitmaps: Vec::new() } }

pub(super) fn minimal_camera() -> Result<Camera, Failure> {
    Ok(Camera {
        placement: Isometry3::translation(1.0, 2.0, 3.0),
        projection: Projection::Perspective(FieldOfView::try_new(Angle::new::<degree>(60.0))?),
        aspect_ratio: StrictlyPositiveFinite::new(16.0 / 9.0)?,
    })
}

pub(super) const JPEG_1X1: &[u8] = &[
    0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x01, 0x00, 0x48, 0x00, 0x48, 0x00, 0x00, 0xFF, 0xC0, 0x00, 0x0B, 0x08, 0x00, 0x01, 0x00, 0x01, 0x01, 0x01, 0x11,
    0x00, 0xFF, 0xD9,
];
