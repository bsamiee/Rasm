use core::iter;
use std::io::{Cursor, Write as _};

use itertools::{Either, Itertools as _, iproduct};
use nalgebra::Vector3;
use nonempty_collections::NEVec;
use rasm_bcf::{BcfError, IfcGuid, Issues, Projection, Topic, TopicUuid, Uuid, ViewpointUuid, merge, newest, read, write};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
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

impl View {
    const fn planes(self) -> usize {
        match self {
            Self::Camera => 0,
            Self::Clipping => 2,
        }
    }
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

    fn viewpoints(self, index: u32) -> impl Iterator<Item = ViewpointUuid> {
        (self.first_shot()..self.first_shot() + VIEWPOINTS).map(move |shot| ViewpointUuid::from_bytes(viewpoint_id(index, shot).into_bytes()))
    }

    fn stated(self, first: u32, issues: &Issues) -> Issues {
        let topics = iter::zip(first.., issues.topics.values())
            .map(|(index, topic)| {
                let modified = if Self::newer(index) == self { LATER } else { EARLIER };
                let stated = Topic {
                    description: Some(must(self.description(index).parse())),
                    modified_date: Some(Either::Left(must(modified.parse()))),
                    viewpoints: iter::zip(self.viewpoints(index), topic.viewpoints.values().cloned()).collect(),
                    ..topic.clone()
                };
                (topic_key(index), stated)
            })
            .collect();
        must(Issues::new(issues.project.clone(), issues.extensions.clone(), issues.documents.clone(), topics).map_err(|errors| Refused::joined("restated issues", errors)))
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOPICS: [u32; 2] = [10, 1_000];
const VIEWPOINTS: u32 = 2;
const EARLIER: &str = "2026-02-01T00:00:00Z";
const LATER: &str = "2026-03-01T00:00:00Z";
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
                .format_with("", |shot, line| {
                    let id = viewpoint_id(index, shot);
                    line(&format_args!(r#"<ViewPoint Guid="{id}"><Viewpoint>{id}.bcfv</Viewpoint><Index>{shot}</Index></ViewPoint>"#))
                })
                .to_string();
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
        let issues = found.as_ref().map_err(|errors| Refused::joined("BCF read", errors))?;
        let rewritten = write(issues, Cursor::new(Vec::new())).or_refuse("BCF write of the read archive")?.into_inner();
        Refused::unless(read(Cursor::new(rewritten.as_slice())).map_err(|errors| Refused::joined("BCF read of the written archive", errors))? == *issues, "read of write equals the source")?;
        verified(self.topics, self.view, issues)
    }
}

struct Held {
    issues: Issues,
    topics: u32,
    view: View,
}

impl Held {
    fn new(view: View, topics: u32) -> Self {
        Self { issues: must(read(Cursor::new(Archive::new(view, topics).bytes.as_slice())).map_err(|errors| Refused::joined("BCF read of the source archive", errors))), topics, view }
    }

    fn check(&self, found: &Result<Cursor<Vec<u8>>, BcfError>) -> Result<u64, Refused> {
        let reread = read(Cursor::new(found.as_ref().or_refuse("BCF write")?.get_ref().as_slice())).map_err(|errors| Refused::joined("BCF read of the written archive", errors))?;
        Refused::unless(reread == self.issues, "read of write equals the source")?;
        verified(self.topics, self.view, &reread)
    }
}

struct Exchange {
    held: Issues,
    incoming: Issues,
    overlap: Overlap,
    topics: u32,
}

impl Exchange {
    fn new(overlap: Overlap, topics: u32) -> Self {
        let Held { issues, .. } = Held::new(View::Camera, topics);
        Self { held: Side::Held.stated(0, &issues), incoming: Side::Incoming.stated(overlap.offset(topics), &issues), overlap, topics }
    }

    fn merged(&self, found: &Result<Issues, NEVec<BcfError>>) -> Result<u64, Refused> {
        let merged = found.as_ref().map_err(|errors| Refused::joined("BCF merge", errors))?;
        let first = self.overlap.offset(self.topics);
        let total = first + self.topics;
        Refused::unless(merged.topics.keys().copied().eq((0..total).map(topic_key)), "topics are the union by GUID, held ones first")?;
        let descriptions = Iterator::try_collect::<Vec<_>>(&mut iter::zip(0.., merged.topics.values()).map(|(index, topic)| {
            let sides = [(Side::Held, 0..self.topics), (Side::Incoming, first..total)].into_iter().filter(|(_, stated)| stated.contains(&index)).map(|(side, _)| side).collect::<Vec<_>>();
            let winner = match sides.as_slice() {
                [only] => *only,
                _ => Side::newer(index),
            };
            let description = winner.description(index);
            Refused::unless(topic.description.as_ref().map(|text| text.as_str()) == Some(description.as_str()), "later modification states the topic")?;
            Refused::unless(topic.viewpoints.keys().copied().sorted().eq(sides.iter().flat_map(|side| side.viewpoints(index)).sorted()), "viewpoints of every side stating the topic")
                .map(|()| description)
        }))?;
        Ok(digest(descriptions))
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
        .concurrent()
    });
    let writes = iproduct!(View::VARIANTS, TOPICS).map(|(&view, topics)| {
        Case::new(
            Id::new("bcf-write", view.into(), Size::new(u64::from(topics), "topics")),
            Throughput::Elements(u64::from(topics)),
            move || Held::new(view, topics),
            |held| write(&held.issues, Cursor::new(Vec::new())),
            Held::check,
        )
        .concurrent()
    });
    let merges = iproduct!(Overlap::VARIANTS, TOPICS).map(|(&overlap, topics)| {
        Case::per_call(
            Id::new("bcf-merge", overlap.into(), Size::new(u64::from(topics), "topics")),
            Throughput::Elements(u64::from(topics)),
            move || Exchange::new(overlap, topics),
            |exchange| (exchange.held.clone(), exchange.incoming.clone()),
            |_, (held, incoming)| merge(held, incoming, newest),
            Exchange::merged,
        )
    });
    reads.chain(writes).chain(merges)
}

fn topic_id(index: u32) -> Uuid { Uuid::from_u128(u128::from(index) + 1) }

fn topic_key(index: u32) -> TopicUuid { TopicUuid::from_bytes(topic_id(index).into_bytes()) }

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
    let facts = Iterator::try_collect::<Vec<_>>(&mut (0..topics).map(|index| {
        let topic = issues.topics.get(&topic_key(index)).or_refuse("topic of every markup GUID")?;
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
        Iterator::try_collect::<Vec<_>>(&mut (0..VIEWPOINTS).map(|shot| {
            let viewpoint = topic.viewpoints.get(&ViewpointUuid::from_bytes(viewpoint_id(index, shot).into_bytes())).or_refuse("viewpoint of every reference")?;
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
            Ok::<_, Refused>(
                placed
                    .into_iter()
                    .chain(visualization.clipping_planes.iter().flat_map(|plane| [plane.location.coords, plane.direction.into_inner()]))
                    .flat_map(|vector| [vector.x, vector.y, vector.z])
                    .collect_vec(),
            )
        }))
    }))?;
    Ok(digest(facts.into_iter().flatten().flatten().map(|value| ((value * 1.0e6).round() + 0.0).to_le_bytes())))
}
