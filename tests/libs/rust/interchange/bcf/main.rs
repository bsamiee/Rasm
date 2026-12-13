#![feature(deref_patterns, integer_casts)]

use std::io::{Cursor, Read as _, Write as _};

use enum_map::EnumMap;
use indexmap::{IndexMap, IndexSet};
use itertools::Either;
use jiff::Timestamp;
use nalgebra::{Isometry3, Point3, Translation3, UnitQuaternion};
use newtype_uuid::GenericUuid as _;
use nonempty_collections::NEVec;
use rasm_bcf::{
    AspectRatio, BcfError, Camera, Components, Document, DocumentUuid, Extension, FieldOfView, Image, Issues, Project, Text, Topic, TopicUuid, Uuid, Viewpoint, ViewpointUuid, Visualization,
};
use rasm_drawing::{PositiveLength, PositiveLengthError};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::meter;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    Topic,
    NamespacedCamera,
    DanglingReferenceErrors,
    Visualization,
    ColorRefusal,
    ColorContentError,
    ColorConstraintOrEncodingError,
    UpgradedDocument,
    Visibility,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PNG_1X1: &[u8] = &[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
    0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00, 0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D, 0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
    0x44, 0xAE, 0x42, 0x60, 0x82,
];

const JPEG_1X1: &[u8] = &[
    0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x01, 0x00, 0x48, 0x00, 0x48, 0x00, 0x00, 0xFF, 0xC0, 0x00, 0x0B, 0x08, 0x00, 0x01, 0x00, 0x01, 0x01, 0x01, 0x11,
    0x00, 0xFF, 0xD9,
];

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Bcf(#[from] BcfError),
    #[error("multiple BCF errors: {0:?}")]
    BcfMany(NEVec<BcfError>),
    #[error(transparent)]
    Length(#[from] PositiveLengthError),
    #[error(transparent)]
    Time(#[from] jiff::Error),
    #[error(transparent)]
    Zip(#[from] zip::result::ZipError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Utf8(#[from] std::string::FromUtf8Error),
    #[error("invalid image bytes")]
    Image,
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

impl From<NEVec<BcfError>> for Failure {
    fn from(value: NEVec<BcfError>) -> Self { Self::BcfMany(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn text(value: &str) -> Result<Text, Failure> { Ok(Text::try_new(value)?) }

fn png_image() -> Result<Image, Failure> { Image::try_from(PNG_1X1.to_vec().into_boxed_slice()).map_err(|_| Failure::Image) }

fn jpeg_image() -> Result<Image, Failure> { Image::try_from(JPEG_1X1.to_vec().into_boxed_slice()).map_err(|_| Failure::Image) }

fn zip_bytes(entries: &[(&str, &[u8])]) -> Result<Vec<u8>, Failure> {
    let mut writer = ZipWriter::new(Cursor::new(Vec::new()));
    let options = SimpleFileOptions::DEFAULT.compression_method(CompressionMethod::Stored);
    entries.iter().try_for_each(|(name, bytes)| -> Result<(), Failure> {
        writer.start_file(*name, options)?;
        writer.write_all(bytes)?;
        Ok(())
    })?;
    Ok(writer.finish()?.into_inner())
}

fn read_zip_text(bytes: &[u8], name: &str) -> Result<String, Failure> {
    let mut archive = ZipArchive::new(Cursor::new(bytes))?;
    let mut file = archive.by_name(name)?;
    let mut out = String::new();
    file.read_to_string(&mut out)?;
    Ok(out)
}

fn minimal_camera() -> Result<Camera, Failure> {
    Ok(Camera {
        placement: Isometry3::from_parts(Translation3::from(Point3::new(1.0, 2.0, 3.0).coords), UnitQuaternion::identity()),
        projection: rasm_bcf::Projection::Perspective(FieldOfView::try_new(Angle::new::<degree>(60.0))?),
        aspect_ratio: AspectRatio::try_new(16.0 / 9.0)?,
    })
}

fn ortho_camera() -> Result<Camera, Failure> {
    Ok(Camera {
        placement: Isometry3::from_parts(Translation3::from(Point3::new(4.0, -5.0, 6.0).coords), UnitQuaternion::identity()),
        projection: rasm_bcf::Projection::Orthogonal(PositiveLength::try_new(Length::new::<meter>(12.5))?),
        aspect_ratio: AspectRatio::try_new(4.0 / 3.0)?,
    })
}

fn sample_topic(title: &str) -> Result<Topic, Failure> {
    Ok(Topic {
        files: Vec::new(),
        server_assigned_id: None,
        r#type: Some(text("Clash")?),
        status: Some(text("Open")?),
        reference_links: Vec::new(),
        title: text(title)?,
        priority: None,
        index: None,
        labels: IndexSet::new(),
        creation_date: Either::Left("2026-03-15T10:30:00Z".parse::<Timestamp>()?),
        creation_author: text("architect@example.com")?,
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

fn sample_issues(topic_id: TopicUuid, topic: Topic) -> Result<Issues, Failure> {
    Ok(Issues::new(Some(Project { id: text("PRJ-01")?, name: Some(text("Tower")?) }), EnumMap::default(), IndexMap::new(), IndexMap::from([(topic_id, topic)]))?)
}

fn sample_viewpoint(camera: Camera) -> Result<Viewpoint, Failure> {
    Ok(Viewpoint {
        visualization: Some(Visualization { components: Components::default(), camera, lines: Vec::new(), clipping_planes: Vec::new(), bitmaps: Vec::new() }),
        snapshot: Some(png_image()?),
    })
}

fn doc_uuid(raw: u128) -> DocumentUuid { DocumentUuid::from_untyped_uuid(Uuid::from_u128(raw)) }

fn topic_uuid(raw: u128) -> TopicUuid { TopicUuid::from_untyped_uuid(Uuid::from_u128(raw)) }

fn viewpoint_uuid(raw: u128) -> ViewpointUuid { ViewpointUuid::from_untyped_uuid(Uuid::from_u128(raw)) }

fn doc_with(name: &str, bytes: &[u8]) -> Result<Document, Failure> { Ok(Document { filename: text(name)?, description: None, content: bytes.to_vec().into_boxed_slice() }) }

fn extension_map() -> Result<EnumMap<Extension, IndexSet<Text>>, Failure> {
    let mut map = EnumMap::<Extension, IndexSet<Text>>::default();
    map[Extension::TopicType].insert(text("Clash")?);
    map[Extension::TopicStatus].insert(text("Open")?);
    Ok(map)
}

fn timestamp(value: &str) -> Result<Either<Timestamp, jiff::civil::DateTime>, Failure> { Ok(Either::Left(value.parse::<Timestamp>()?)) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod archive;
mod ids;
mod merge;
mod upgrade21;
mod visualization;
