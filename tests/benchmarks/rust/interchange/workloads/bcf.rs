use core::iter;
use std::io::{Cursor, Write as _};

use itertools::{Either, Itertools as _, iproduct};
use nalgebra::Vector3;
use newtype_uuid::TypedUuid;
use rasm_bcf::{IfcGuid, Issues, Projection, Topic, Uuid, Viewpoint, merge, newest, read, write};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use strum::VariantArray as _;
use uom::si::angle::degree;
use uom::si::length::meter;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum View {
    Camera,
    Clipping,
}

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Overlap {
    Disjoint,
    Shared,
}

impl Overlap {
    const fn offset(self, topics: u32) -> u32 {
        match self {
            Self::Disjoint => topics,
            Self::Shared => 0,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, strum::IntoStaticStr)]
#[strum(serialize_all = "kebab-case")]
enum Side {
    Held,
    Incoming,
}

impl Side {
    const fn newer(index: u32) -> Self { if index.is_multiple_of(2) { Self::Incoming } else { Self::Held } }

    const fn first_shot(self) -> u32 {
        match self {
            Self::Held => 0,
            Self::Incoming => VIEWPOINTS,
        }
    }

    fn description(self, index: u32) -> String { format!("Floor {index} as {} states it", <&str>::from(self)) }

    fn viewpoints(self, index: u32) -> impl Iterator<Item = TypedUuid<Viewpoint>> { (self.first_shot()..self.first_shot() + VIEWPOINTS).map(move |shot| viewpoint_id(index, shot)) }

    fn stated(self, first: u32, issues: &Issues) -> Issues {
        let topics = iter::zip(first.., issues.topics.values())
            .map(|(index, topic)| {
                let modified = if Self::newer(index) == self { "2026-03-01T00:00:00Z" } else { "2026-02-01T00:00:00Z" };
                let stated = Topic {
                    description: Some(must(self.description(index).parse())),
                    modified_date: Some(Either::Left(must(modified.parse()))),
                    viewpoints: iter::zip(self.viewpoints(index), topic.viewpoints.values().cloned()).collect(),
                    ..topic.clone()
                };
                (topic_id(index), stated)
            })
            .collect();
        must(Issues::new(issues.project.clone(), issues.extensions.clone(), issues.documents.clone(), topics).map_err(Refused::joining("restated issues")))
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOPICS: [u32; 2] = [10, 1_000];
const VIEWPOINTS: u32 = 2;
const DESCRIPTION: &str = "Inspect floor ";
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
                .format_with("", |shot, line| {
                    let id = viewpoint_id(index, shot);
                    line(&format_args!(r#"<ViewPoint Guid="{id}"><Viewpoint>{id}.bcfv</Viewpoint><Index>{shot}</Index></ViewPoint>"#))
                })
                .to_string();
            let markup = format!(
                "<Markup><Topic Guid=\"{topic}\" TopicType=\"Clash\" TopicStatus=\"Open\"><Title>Façade &amp; structure 東京</Title>\
                 <CreationDate>2026-01-01T00:00:00Z</CreationDate><CreationAuthor>coordinator@example.com</CreationAuthor>\
                 <Description>{DESCRIPTION}{index}</Description><Viewpoints>{references}</Viewpoints></Topic></Markup>"
            );
            iter::once((format!("{topic}/markup.bcf"), markup)).chain((0..VIEWPOINTS).map(move |shot| {
                let id = viewpoint_id(index, shot);
                let component = IfcGuid::from(component_id(index, shot));
                let (camera, projection, direction) = match shot {
                    0 => ("PerspectiveCamera", "<FieldOfView>60</FieldOfView>", "<X>0</X><Y>0</Y><Z>1</Z>"),
                    _ => ("OrthogonalCamera", "<ViewToWorldScale>10</ViewToWorldScale>", "<X>2</X><Y>0</Y><Z>0</Z>"),
                };
                let clipping = match view {
                    View::Camera => String::new(),
                    View::Clipping => format!(
                        "<ClippingPlanes><ClippingPlane><Location><X>{index}</X><Y>0</Y><Z>0</Z></Location><Direction><X>2</X><Y>0</Y><Z>0</Z></Direction></ClippingPlane>\
                         <ClippingPlane><Location><X>{index}</X><Y>10</Y><Z>20</Z></Location><Direction><X>0</X><Y>-3</Y><Z>0</Z></Direction></ClippingPlane></ClippingPlanes>"
                    ),
                };
                (
                    format!("{topic}/{id}.bcfv"),
                    format!(
                        "<VisualizationInfo Guid=\"{id}\"><Components><Selection><Component IfcGuid=\"{component}\"/></Selection></Components><{camera}>\
                     <CameraViewPoint><X>{index}</X><Y>{shot}</Y><Z>30</Z></CameraViewPoint><CameraDirection>{direction}</CameraDirection>\
                     <CameraUpVector><X>0</X><Y>1</Y><Z>0</Z></CameraUpVector>{projection}<AspectRatio>1.5</AspectRatio></{camera}>{clipping}</VisualizationInfo>"
                    ),
                )
            }))
        });
        let mut writer = ZipWriter::new(Cursor::new(Vec::new()));
        iter::once(("bcf.version".to_owned(), r#"<?xml version="1.0" encoding="UTF-8"?><Version VersionId="3.0"/>"#.to_owned())).chain(entries).for_each(|(name, xml)| {
            must(writer.start_file(name, SimpleFileOptions::DEFAULT.compression_method(CompressionMethod::Deflated)));
            must(writer.write_all(xml.as_bytes()));
        });
        Self { bytes: must(writer.finish()).into_inner(), topics, view }
    }
}

struct Held {
    issues: Issues,
    topics: u32,
    view: View,
}

impl Held {
    fn new(view: View, topics: u32) -> Self {
        Self { issues: must(read(Cursor::new(Archive::new(view, topics).bytes.as_slice())).map_err(Refused::joining("BCF read of the source archive"))), topics, view }
    }
}

struct Exchange {
    held: Issues,
    incoming: Issues,
    overlap: Overlap,
    topics: u32,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(View::VARIANTS, TOPICS),
        |(&view, topics)| Id::new("bcf-read", view.into(), Size::new(u64::from(topics), "topics")),
        |(&view, topics)| Archive::new(view, topics),
        |archive| read(Cursor::new(archive.bytes.as_slice())),
        |archive, found| {
            let issues = found.as_ref().map_err(Refused::joining("BCF read"))?;
            let rewritten = write(issues, Cursor::new(Vec::new())).or_refuse("BCF write of the read archive")?.into_inner();
            Refused::unless(read(Cursor::new(rewritten.as_slice())).map_err(Refused::joining("BCF read of the written archive"))? == *issues, "read of write equals the source")?;
            verified(archive.topics, archive.view, issues)
        },
    )
    .map(Case::concurrent)
    .chain(
        Case::new(
            iproduct!(View::VARIANTS, TOPICS),
            |(&view, topics)| Id::new("bcf-write", view.into(), Size::new(u64::from(topics), "topics")),
            |(&view, topics)| Held::new(view, topics),
            |held| write(&held.issues, Cursor::new(Vec::new())),
            |held, found| {
                let reread = read(Cursor::new(found.as_ref().or_refuse("BCF write")?.get_ref().as_slice())).map_err(Refused::joining("BCF read of the written archive"))?;
                Refused::unless(reread == held.issues, "read of write equals the source")?;
                verified(held.topics, held.view, &reread)
            },
        )
        .map(Case::concurrent),
    )
    .chain(Case::per_call(
        iproduct!(Overlap::VARIANTS, TOPICS),
        |(&overlap, topics)| Id::new("bcf-merge", overlap.into(), Size::new(u64::from(topics), "topics")),
        |(&overlap, topics)| {
            let Held { issues, .. } = Held::new(View::Camera, topics);
            Exchange { held: Side::Held.stated(0, &issues), incoming: Side::Incoming.stated(overlap.offset(topics), &issues), overlap, topics }
        },
        |exchange| (exchange.held.clone(), exchange.incoming.clone()),
        |_, (held, incoming)| merge(held, incoming, newest),
        |exchange, found| {
            let merged = found.as_ref().map_err(Refused::joining("BCF merge"))?;
            let first = exchange.overlap.offset(exchange.topics);
            let total = first + exchange.topics;
            Refused::unless(merged.topics.keys().copied().eq((0..total).map(topic_id)), "topics are the union by GUID, held ones first")?;
            let descriptions = iter::zip(0.., merged.topics.values())
                .map(|(index, topic)| {
                    let held = index < exchange.topics;
                    let incoming = (first..total).contains(&index);
                    let newer = Side::newer(index);
                    let description = held.then_some(Side::Held).xor(incoming.then_some(Side::Incoming)).unwrap_or(newer).description(index);
                    Refused::unless(topic.description.as_deref() == Some(&description), "later modification states the topic")?;
                    Refused::unless(
                        topic
                            .viewpoints
                            .keys()
                            .copied()
                            .sorted()
                            .eq(iter::chain(held.then_some(Side::Held.viewpoints(index)), incoming.then_some(Side::Incoming.viewpoints(index))).flatten().sorted()),
                        "viewpoints of every side stating the topic",
                    )?;
                    Ok::<_, Refused>(description)
                })
                .collect::<Result<Vec<_>, _>>()?;
            Ok(digest(descriptions))
        },
    ))
}

fn topic_id(index: u32) -> TypedUuid<Topic> { TypedUuid::from_u128(u128::from(index) + 1) }

fn viewpoint_id(index: u32, shot: u32) -> TypedUuid<Viewpoint> { TypedUuid::from_u128(0x1000 + u128::from(index * VIEWPOINTS + shot)) }

fn component_id(index: u32, shot: u32) -> Uuid { Uuid::from_u128(0x2000 + u128::from(index * VIEWPOINTS + shot)) }

fn verified(topics: u32, view: View, issues: &Issues) -> Result<u64, Refused> {
    Refused::equal(u32::try_from(issues.topics.len()).or_refuse("topic count")?, topics, "one topic per markup entry")?;
    let facts = (0..topics)
        .map(|index| {
            let topic = issues.topics.get(&topic_id(index)).or_refuse("topic of every markup GUID")?;
            let floor = topic
                .description
                .as_ref()
                .and_then(|text| text.as_str().strip_prefix(DESCRIPTION))
                .filter(|suffix| u32::try_from(suffix.len()).ok() == Some(index.checked_ilog10().map_or(1, |power| power + 1)));
            Refused::unless(
                topic.title.as_str() == "Façade & structure 東京"
                    && topic.r#type.as_ref().map(|kind| kind.as_str()) == Some("Clash")
                    && topic.status.as_ref().map(|status| status.as_str()) == Some("Open")
                    && topic.creation_author.as_str() == "coordinator@example.com"
                    && floor.or_refuse("floor suffix")?.parse::<u32>().or_refuse("floor index")? == index,
                "topic markup",
            )?;
            Refused::equal(u32::try_from(topic.viewpoints.len()).or_refuse("viewpoint count")?, VIEWPOINTS, "viewpoints per topic")?;
            (0..VIEWPOINTS)
                .map(|shot| {
                    let viewpoint = topic.viewpoints.get(&viewpoint_id(index, shot)).or_refuse("viewpoint of every reference")?;
                    let visualization = viewpoint.visualization.as_ref().or_refuse("visualization of every viewpoint")?;
                    let selected = visualization
                        .components
                        .selection
                        .iter()
                        .exactly_one()
                        .ok()
                        .and_then(|component| component.reference.as_ref().left().copied())
                        .or_refuse("one selected IFC GUID per viewpoint")?;
                    Refused::unless(Uuid::from(selected) == component_id(index, shot), "selected component GUID")?;
                    let camera = visualization.camera;
                    let (scale, direction) = match (shot, camera.projection) {
                        (0, Projection::Perspective(field)) => Some((field.into_inner().get::<degree>() - 60.0, Vector3::z())),
                        (1, Projection::Orthogonal(scale)) => Some((scale.get::<meter>() - 10.0, Vector3::x())),
                        (_, Projection::Perspective(_) | Projection::Orthogonal(_)) => None,
                    }
                    .or_refuse("perspective then orthogonal camera")?;
                    let placed = [camera.placement.translation.vector, camera.placement.rotation * Vector3::z(), camera.placement.rotation * Vector3::y()];
                    iter::zip(placed, [Vector3::new(f64::from(index), f64::from(shot), 30.0), direction, Vector3::y()])
                        .try_for_each(|(found, expected)| Refused::unless((found - expected).norm() < TOLERANCE, "camera point, direction and up vector"))?;
                    Refused::unless(scale.abs() < TOLERANCE && (camera.aspect_ratio.into_inner() - 1.5).abs() < TOLERANCE, "field of view, world scale and aspect ratio")?;
                    Refused::equal(
                        visualization.clipping_planes.len(),
                        match view {
                            View::Camera => 0,
                            View::Clipping => 2,
                        },
                        "clipping planes per viewpoint",
                    )?;
                    iter::zip(&visualization.clipping_planes, [(Vector3::new(f64::from(index), 0.0, 0.0), Vector3::x()), (Vector3::new(f64::from(index), 10.0, 20.0), -Vector3::y())]).try_for_each(
                        |(plane, (location, normal))| {
                            Refused::unless((plane.location.coords - location).norm() < TOLERANCE && (plane.direction.into_inner() - normal).norm() < TOLERANCE, "clipping plane")
                        },
                    )?;
                    Ok::<_, Refused>(
                        iter::chain(placed, visualization.clipping_planes.iter().flat_map(|plane| [plane.location.coords, plane.direction.into_inner()]))
                            .flat_map(|vector| [vector.x, vector.y, vector.z])
                            .collect_vec(),
                    )
                })
                .collect::<Result<Vec<_>, _>>()
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(digest(facts.into_iter().flatten().flatten().map(|value| ((value * 1.0e6).round() + 0.0).to_le_bytes())))
}
