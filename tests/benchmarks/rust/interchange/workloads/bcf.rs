use core::iter;
use std::io::{Cursor, Write as _};

use itertools::{Itertools as _, iproduct};
use nalgebra::Vector3;
use nonempty_collections::NEVec;
use rasm_bcf::{BcfError, IfcGuid, Issues, Projection, TopicUuid, Uuid, ViewpointUuid, read, write};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use strum::VariantArray as _;
use uom::si::angle::degree;
use uom::si::length::meter;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

use super::joined;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum View {
    Camera,
    Clipping,
}

impl View {
    const fn planes(self) -> usize {
        match self {
            Self::Camera => 0,
            Self::Clipping => 2,
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOPICS: [u32; 2] = [10, 500];
const VIEWPOINTS: u32 = 2;
const TITLE: &str = "Façade & structure 東京";
const VERSION: &str = r#"<?xml version="1.0" encoding="UTF-8"?><Version VersionId="3.0"/>"#;
const TOLERANCE: f64 = 5.0e-10;

// --- [MODELS] --------------------------------------------------------------------------

struct Archive {
    bytes: Vec<u8>,
    topics: u32,
    view: View,
}

impl Archive {
    fn new(view: View, topics: u32) -> Self {
        let entries = (0..topics).flat_map(|index| {
            let topic = topic_id(index);
            let references = (0..VIEWPOINTS)
                .map(|shot| {
                    let id = viewpoint_id(index, shot);
                    format!(r#"<ViewPoint Guid="{id}"><Viewpoint>{id}.bcfv</Viewpoint><Index>{shot}</Index></ViewPoint>"#)
                })
                .collect::<String>();
            let markup = format!(
                r#"<Markup><Topic Guid="{topic}" TopicType="Clash" TopicStatus="Open"><Title>Façade &amp; structure 東京</Title><CreationDate>2026-01-01T00:00:00Z</CreationDate><CreationAuthor>coordinator@example.com</CreationAuthor><Description>Inspect floor {index}</Description><Viewpoints>{references}</Viewpoints></Topic></Markup>"#
            );
            iter::once((format!("{topic}/markup.bcf"), markup)).chain((0..VIEWPOINTS).map(move |shot| (format!("{topic}/{}.bcfv", viewpoint_id(index, shot)), visualization(view, index, shot))))
        });
        let mut writer = ZipWriter::new(Cursor::new(Vec::new()));
        iter::once(("bcf.version".to_owned(), VERSION.to_owned())).chain(entries).for_each(|(name, xml)| {
            must(writer.start_file(name, SimpleFileOptions::DEFAULT.compression_method(CompressionMethod::Deflated)));
            must(writer.write_all(xml.as_bytes()));
        });
        Self { bytes: must(writer.finish()).into_inner(), topics, view }
    }

    fn check(&self, found: &Result<Issues, NEVec<BcfError>>) -> Result<u64, Refused> {
        let issues = found.as_ref().map_err(joined).or_refuse("BCF read")?;
        let rewritten = write(issues, Cursor::new(Vec::new())).or_refuse("BCF write of the read archive")?.into_inner();
        Refused::unless(read(Cursor::new(rewritten.as_slice())).map_err(joined).or_refuse("BCF read of the written archive")? == *issues, "read of write equals the source")?;
        verified(self.topics, self.view, issues)
    }
}

struct Held {
    issues: Issues,
    topics: u32,
    view: View,
}

impl Held {
    fn new(view: View, topics: u32) -> Self { Self { issues: must(read(Cursor::new(Archive::new(view, topics).bytes.as_slice())).map_err(joined)), topics, view } }

    fn check(&self, found: &Result<Cursor<Vec<u8>>, BcfError>) -> Result<u64, Refused> {
        let reread = read(Cursor::new(found.as_ref().or_refuse("BCF write")?.get_ref().as_slice())).map_err(joined).or_refuse("BCF read of the written archive")?;
        Refused::unless(reread == self.issues, "read of write equals the source")?;
        verified(self.topics, self.view, &reread)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let reads = iproduct!(View::VARIANTS, TOPICS).map(|(&view, topics)| {
        Case::new(
            Id::new("bcf-read", view.into(), Size::new(u64::from(topics), "topics")),
            Throughput::Elements(u64::from(topics)),
            move || Archive::new(view, topics),
            |archive| read(Cursor::new(archive.bytes.as_slice())),
            Archive::check,
        )
    });
    let writes = iproduct!(View::VARIANTS, TOPICS).map(|(&view, topics)| {
        Case::new(
            Id::new("bcf-write", view.into(), Size::new(u64::from(topics), "topics")),
            Throughput::Elements(u64::from(topics)),
            move || Held::new(view, topics),
            |held| write(&held.issues, Cursor::new(Vec::new())),
            Held::check,
        )
    });
    reads.chain(writes)
}

fn topic_id(index: u32) -> Uuid { Uuid::from_u128(u128::from(index) + 1) }

fn viewpoint_id(index: u32, shot: u32) -> Uuid { Uuid::from_u128(0x1000 + u128::from(index * VIEWPOINTS + shot)) }

fn component_id(index: u32, shot: u32) -> Uuid { Uuid::from_u128(0x2000 + u128::from(index * VIEWPOINTS + shot)) }

fn visualization(view: View, index: u32, shot: u32) -> String {
    let id = viewpoint_id(index, shot);
    let component = IfcGuid::from(component_id(index, shot));
    let (camera, projection, direction) = match shot {
        0 => ("PerspectiveCamera", "<FieldOfView>60</FieldOfView>", "<X>0</X><Y>0</Y><Z>1</Z>"),
        _ => ("OrthogonalCamera", "<ViewToWorldScale>10</ViewToWorldScale>", "<X>2</X><Y>0</Y><Z>0</Z>"),
    };
    let clipping = match view {
        View::Camera => String::new(),
        View::Clipping => format!(
            "<ClippingPlanes><ClippingPlane><Location><X>{index}</X><Y>0</Y><Z>0</Z></Location><Direction><X>2</X><Y>0</Y><Z>0</Z></Direction></ClippingPlane><ClippingPlane><Location><X>{index}</X><Y>10</Y><Z>20</Z></Location><Direction><X>0</X><Y>-3</Y><Z>0</Z></Direction></ClippingPlane></ClippingPlanes>"
        ),
    };
    format!(
        r#"<VisualizationInfo Guid="{id}"><Components><Selection><Component IfcGuid="{component}"/></Selection></Components><{camera}><CameraViewPoint><X>{index}</X><Y>{shot}</Y><Z>30</Z></CameraViewPoint><CameraDirection>{direction}</CameraDirection><CameraUpVector><X>0</X><Y>1</Y><Z>0</Z></CameraUpVector>{projection}<AspectRatio>1.5</AspectRatio></{camera}>{clipping}</VisualizationInfo>"#
    )
}

fn verified(topics: u32, view: View, issues: &Issues) -> Result<u64, Refused> {
    Refused::equal(u32::try_from(issues.topics.len()).or_refuse("topic count")?, topics, "one topic per markup entry")?;
    let facts = (0..topics)
        .map(|index| {
            let topic = issues.topics.get(&topic_id(index).to_string().parse::<TopicUuid>().or_refuse("topic GUID text")?).or_refuse("topic of every markup GUID")?;
            let description = format!("Inspect floor {index}");
            Refused::unless(
                topic.title.as_str() == TITLE
                    && topic.r#type.as_ref().map(|kind| kind.as_str()) == Some("Clash")
                    && topic.status.as_ref().map(|status| status.as_str()) == Some("Open")
                    && topic.creation_author.as_str() == "coordinator@example.com"
                    && topic.description.as_ref().map(|text| text.as_str()) == Some(description.as_str()),
                "topic markup",
            )?;
            Refused::equal(u32::try_from(topic.viewpoints.len()).or_refuse("viewpoint count")?, VIEWPOINTS, "viewpoints per topic")?;
            (0..VIEWPOINTS)
                .map(|shot| {
                    let viewpoint = topic.viewpoints.get(&viewpoint_id(index, shot).to_string().parse::<ViewpointUuid>().or_refuse("viewpoint GUID text")?).or_refuse("viewpoint of every reference")?;
                    let visualization = viewpoint.visualization.as_ref().or_refuse("visualization of every viewpoint")?;
                    let selected = match visualization.components.selection.as_slice() {
                        [component] => component.reference.as_ref().left().copied(),
                        _ => None,
                    }
                    .or_refuse("one selected IFC GUID per viewpoint")?;
                    Refused::unless(Uuid::from(selected) == component_id(index, shot), "selected component GUID")?;
                    let camera = visualization.camera;
                    let (scale, direction) = match (shot, camera.projection) {
                        (0, Projection::Perspective(field)) => Some((field.into_inner().get::<degree>() - 60.0, Vector3::z())),
                        (1, Projection::Orthogonal(scale)) => Some((scale.get::<meter>() - 10.0, Vector3::x())),
                        _ => None,
                    }
                    .or_refuse("perspective then orthogonal camera")?;
                    let placed = [camera.placement.translation.vector, camera.placement.rotation * Vector3::z(), camera.placement.rotation * Vector3::y()];
                    iter::zip(placed, [Vector3::new(f64::from(index), f64::from(shot), 30.0), direction, Vector3::y()])
                        .try_for_each(|(found, expected)| Refused::unless((found - expected).norm() < TOLERANCE, "camera point, direction and up vector"))?;
                    Refused::unless(scale.abs() < TOLERANCE && (camera.aspect_ratio.into_inner() - 1.5).abs() < TOLERANCE, "field of view, world scale and aspect ratio")?;
                    Refused::equal(visualization.clipping_planes.len(), view.planes(), "clipping planes per viewpoint")?;
                    iter::zip(&visualization.clipping_planes, [(Vector3::new(f64::from(index), 0.0, 0.0), Vector3::x()), (Vector3::new(f64::from(index), 10.0, 20.0), -Vector3::y())]).try_for_each(
                        |(plane, (location, normal))| Refused::unless((plane.location.coords - location).norm() < TOLERANCE && (plane.direction.into_inner() - normal).norm() < TOLERANCE, "clipping plane"),
                    )?;
                    Ok::<_, Refused>(placed
                        .into_iter()
                        .chain(visualization.clipping_planes.iter().flat_map(|plane| [plane.location.coords, plane.direction.into_inner()]))
                        .flat_map(|vector| [vector.x, vector.y, vector.z])
                        .collect_vec())
                })
                .try_collect::<Vec<_>>()
        })
        .try_collect::<Vec<_>>()?;
    Ok(digest(facts.into_iter().flatten().flatten().map(|value| ((value * 1.0e6).round() + 0.0).to_le_bytes())))
}
