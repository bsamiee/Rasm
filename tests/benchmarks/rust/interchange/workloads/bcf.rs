use core::fmt::Write as _;
use core::hint::black_box;
use core::iter;
use std::io::{Cursor, Write as _};

use indexmap::IndexMap;
use nalgebra::Vector3;
use rasm_bcf::{IfcGuid, Issues, Projection, Topic, TopicUuid, Uuid, ViewpointUuid, read};
use rasm_bench::{assert_digest, must};
use uom::si::angle::degree;
use uom::si::length::meter;
use xxhash_rust::xxh3::Xxh3;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

use super::{Failure, Prepared, Regime, must_many, prepared};

// --- [CONSTANTS] -----------------------------------------------------------------------

const VIEWPOINTS: u32 = 2;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn topic_id(index: u32) -> Uuid { Uuid::from_u128(u128::from(index) + 1) }

fn viewpoint_id(index: u32, view: u32) -> Uuid { Uuid::from_u128(0x1000 + u128::from(index * VIEWPOINTS + view)) }

fn component_id(index: u32, view: u32) -> Uuid { Uuid::from_u128(0x2000 + u128::from(index * VIEWPOINTS + view)) }

fn verify(count: u32, views: u32, regime: Regime, issues: &Issues) -> u64 {
    const TITLE: &str = "Façade & structure 東京";
    fn geometry_digest(expected: &mut Xxh3, actual: &mut Xxh3, pairs: impl IntoIterator<Item = (f64, f64)>) {
        for (want, got) in pairs {
            assert!((got - want).abs() < 5.0e-10, "expected geometry scalar {want}, got {got}");
            expected.update(&((want * 1.0e6).round() + 0.0).to_bits().to_le_bytes());
            actual.update(&((got * 1.0e6).round() + 0.0).to_bits().to_le_bytes());
        }
    }
    let topics: &IndexMap<TopicUuid, Topic> = issues.as_ref();
    assert_eq!(topics.len(), must(usize::try_from(count)), "archive topic count");
    let (mut expected, mut actual) = (Xxh3::new(), Xxh3::new());
    for index in 0..count {
        let id = topic_id(index);
        let (found, topic) = must(topics.get_key_value(&must(id.to_string().parse::<TopicUuid>())).ok_or("topic GUID"));
        expected.update(id.to_string().as_bytes());
        actual.update(found.to_string().as_bytes());
        let description = format!("Inspect floor {index}");
        for (want, got) in [
            (TITLE, Some(topic.title.as_str())),
            ("Clash", topic.r#type.as_ref().map(|kind| kind.as_str())),
            ("Open", topic.status.as_ref().map(|status| status.as_str())),
            ("coordinator@example.com", Some(topic.creation_author.as_str())),
            (description.as_str(), topic.description.as_ref().map(|content| content.as_str())),
        ] {
            assert_eq!(got, Some(want), "topic {index} markup");
            expected.update(want.as_bytes());
            actual.update(must(got.ok_or("topic markup")).as_bytes());
        }
        assert_eq!(topic.viewpoints.len(), must(usize::try_from(views)), "topic viewpoint count");
        for view in 0..views {
            let view_id = viewpoint_id(index, view);
            let (found_view, viewpoint) = must(topic.viewpoints.get_key_value(&must(view_id.to_string().parse::<ViewpointUuid>())).ok_or("viewpoint GUID"));
            expected.update(view_id.to_string().as_bytes());
            actual.update(found_view.to_string().as_bytes());
            let visualization = must(viewpoint.visualization.as_ref().ok_or("visualization"));
            assert_eq!(visualization.components.selection.len(), 1, "one selected component per viewpoint");
            let selected = must(visualization.components.selection.first().and_then(|component| component.reference.as_ref().left()).copied().ok_or("selected IFC GUID"));
            expected.update(component_id(index, view).as_bytes());
            actual.update(Uuid::from(selected).as_bytes());
            let camera = visualization.camera;
            let (direction, projection) = match view {
                0 => (Vector3::z(), 60.0),
                _ => (Vector3::x(), 10.0),
            };
            let observed_projection = match (view, camera.projection) {
                (0, Projection::Perspective(fov)) => fov.into_inner().get::<degree>(),
                (1, Projection::Orthogonal(scale)) => scale.get::<meter>(),
                (0, Projection::Orthogonal(_)) | (1, Projection::Perspective(_)) | (2.., Projection::Perspective(_) | Projection::Orthogonal(_)) => must(Err(Failure::UnexpectedProjection(view))),
            };
            let expected_geometry = [Vector3::new(f64::from(index), f64::from(view), 30.0), direction, Vector3::y()];
            let observed_geometry = [camera.placement.translation.vector, camera.placement.rotation * Vector3::z(), camera.placement.rotation * Vector3::y()];
            geometry_digest(
                &mut expected,
                &mut actual,
                expected_geometry
                    .into_iter()
                    .flat_map(|vector| [vector.x, vector.y, vector.z])
                    .chain([1.5, projection])
                    .zip(observed_geometry.into_iter().flat_map(|vector| [vector.x, vector.y, vector.z]).chain([camera.aspect_ratio.into_inner(), observed_projection])),
            );
            assert_eq!(
                visualization.clipping_planes.len(),
                match regime {
                    Regime::Compact => 0,
                    Regime::Complex => 2,
                },
                "viewpoint clipping-plane count"
            );
            for (plane, (location, normal)) in
                iter::zip(&visualization.clipping_planes, [(Vector3::new(f64::from(index), 0.0, 0.0), Vector3::x()), (Vector3::new(f64::from(index), 10.0, 20.0), -Vector3::y())])
            {
                geometry_digest(&mut expected, &mut actual, location.iter().chain(normal.iter()).copied().zip(plane.location.coords.iter().chain(plane.direction.iter()).copied()));
            }
        }
    }
    let digest = actual.digest();
    must(assert_digest(expected.digest(), digest));
    digest
}

pub(super) fn parse(count: u32, regime: Regime) -> Prepared {
    fn fixture(count: u32, views: u32, regime: Regime) -> Vec<u8> {
        let entries = (0..count).flat_map(|index| {
            let topic = topic_id(index);
            let mut references = String::new();
            for view in 0..views {
                let id = viewpoint_id(index, view);
                must(write!(references, r#"<ViewPoint Guid="{id}"><Viewpoint>{id}.bcfv</Viewpoint><Index>{view}</Index></ViewPoint>"#));
            }
            let markup = (
                format!("{topic}/markup.bcf"),
                format!(
                    r#"<Markup><Topic Guid="{topic}" TopicType="Clash" TopicStatus="Open">
                  <Title>Façade &amp; structure 東京</Title>
                  <CreationDate>2026-01-01T00:00:00Z</CreationDate>
                  <CreationAuthor>coordinator@example.com</CreationAuthor>
                  <Description>Inspect floor {index}</Description>
                  <Viewpoints>{references}</Viewpoints></Topic></Markup>"#
                ),
            );
            iter::once(markup).chain((0..views).map(move |view| {
                let id = viewpoint_id(index, view);
                let (camera, projection, direction) = match view {
                    0 => ("PerspectiveCamera", "<FieldOfView>60</FieldOfView>", "<X>0</X><Y>0</Y><Z>1</Z>"),
                    _ => ("OrthogonalCamera", "<ViewToWorldScale>10</ViewToWorldScale>", "<X>2</X><Y>0</Y><Z>0</Z>"),
                };
                let component = IfcGuid::from(component_id(index, view));
                let clipping = match regime {
                    Regime::Compact => String::new(),
                    Regime::Complex => format!(
                        "<ClippingPlanes>
                    <ClippingPlane><Location><X>{index}</X><Y>0</Y><Z>0</Z></Location><Direction><X>2</X><Y>0</Y><Z>0</Z></Direction></ClippingPlane>
                    <ClippingPlane><Location><X>{index}</X><Y>10</Y><Z>20</Z></Location><Direction><X>0</X><Y>-3</Y><Z>0</Z></Direction></ClippingPlane>
                  </ClippingPlanes>"
                    ),
                };
                (
                    format!("{topic}/{id}.bcfv"),
                    format!(
                        r#"<VisualizationInfo Guid="{id}">
                      <Components><Selection><Component IfcGuid="{component}"/></Selection></Components>
                      <{camera}>
                        <CameraViewPoint><X>{index}</X><Y>{view}</Y><Z>30</Z></CameraViewPoint>
                        <CameraDirection>{direction}</CameraDirection>
                        <CameraUpVector><X>0</X><Y>1</Y><Z>0</Z></CameraUpVector>
                        {projection}<AspectRatio>1.5</AspectRatio>
                      </{camera}>
                      {clipping}</VisualizationInfo>"#
                    ),
                )
            }))
        });
        let mut writer = ZipWriter::new(Cursor::new(Vec::new()));
        for (name, xml) in iter::once(("bcf.version".to_owned(), r#"<?xml version="1.0" encoding="UTF-8"?><Version VersionId="3.0"/>"#.to_owned())).chain(entries) {
            must(writer.start_file(name, SimpleFileOptions::DEFAULT.compression_method(CompressionMethod::Deflated)));
            must(writer.write_all(xml.as_bytes()));
        }
        must(writer.finish()).into_inner()
    }
    let views = match regime {
        Regime::Compact => 1,
        Regime::Complex => VIEWPOINTS,
    };
    let bytes = fixture(count, views, regime);
    prepared(move || must_many(read(Cursor::new(black_box(&bytes)))), move |issues| verify(count, views, regime, issues))
}
